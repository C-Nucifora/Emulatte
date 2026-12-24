import Darwin
import EngineClient
import Foundation
import Hypervisor

public enum PlayerPaths {
  public static let identifier = "org.local.emulatte"
  public static let support = URL.applicationSupportDirectory.appending(
    path: "Emulatte", directoryHint: .isDirectory)
  public static let launchers = FileManager.default.homeDirectoryForCurrentUser
    .appending(path: "Applications/Emulatte", directoryHint: .isDirectory)
  public static let session = support.appending(path: "Session.json")

  public static func privateDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var status = stat()
    guard lstat(directory.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
      status.st_uid == getuid(), status.st_mode & 0o077 == 0
    else {
      throw PlayerError("Use a private folder owned by this Mac account. Check \(directory.path).")
    }
  }
}

private let instanceStore = InstanceStore(support: PlayerPaths.support)

public struct RuntimeConfiguration: Codable, Equatable, Sendable {
  public enum Mode: String, Codable, Sendable { case managed, attach }
  public static let suggestedDataSizeGiB = 64
  public static let standardEngineName = "avo-vmm"
  public static let developerEngineName = "avo-vmm-dev"
  public static let acceptedEngineNames: Set<String> = [standardEngineName, developerEngineName]
  public var mode: Mode = .managed
  public var executable: URL?
  /// Explicitly selecting a folder imports its current contents on the next start.
  /// An ordinary restart reopens the saved private snapshot.
  public var images: URL? {
    didSet { selection = nil }
  }
  public var selection: InstanceSelection?
  private var requestedSizeGiB: Int?
  public var dataSizeGiB: Int {
    get { selection?.dataSizeGiB ?? requestedSizeGiB ?? Self.suggestedDataSizeGiB }
    set { if selection == nil { requestedSizeGiB = newValue } }
  }
  public var renderer: URL?
  public var activeRuntime: URL?
  // The pinned engine's defaults. Every value is editable in the library.
  public var cpus = 4
  public var memoryMiB = 4096
  public var displayWidth = 720
  public var displayHeight = 1280
  public var refreshRate = 60

  public init() {}

  public static var availableInstanceSpaceGiB: Int? { instanceStore.availableSpaceGiB }

  public static var maximumCPUs: Int? {
    #if arch(arm64)
      var count: UInt32 = 0
      if hv_vm_get_max_vcpu_count(&count) == HV_SUCCESS, count > 0 { return Int(count) }
    #endif
    return nil
  }

  public var isConfigured: Bool {
    mode == .managed ? executable != nil && images != nil : activeRuntime != nil
  }

  public var isDeveloperEngine: Bool {
    mode == .managed && executable?.lastPathComponent == Self.developerEngineName
  }

  public func validate() throws {
    let files = FileManager.default
    if mode == .attach {
      guard let activeRuntime else { throw PlayerError("Choose a running engine's socket folder.") }
      var status = stat()
      guard lstat(activeRuntime.path, &status) == 0, status.st_uid == getuid(),
        status.st_mode & S_IFMT == S_IFDIR, status.st_mode & 0o077 == 0
      else { throw PlayerError("The socket folder must be private to your Mac account.") }
      for name in ["control.sock", "vsock.sock"] {
        let path = activeRuntime.appending(path: name).path
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK,
          status.st_uid == getuid()
        else { throw PlayerError("No active \(name) in the selected folder.") }
      }
      return
    }
    guard let executable, executable.isFileURL,
      Self.acceptedEngineNames.contains(executable.lastPathComponent),
      files.isExecutableFile(atPath: executable.path),
      try executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    else { throw PlayerError("Choose a trusted, executable copy of avo-vmm or avo-vmm-dev.") }
    guard let images else { throw PlayerError("Choose the folder containing the Android images.") }
    guard images.isFileURL else { throw PlayerError("Choose an image folder on this Mac.") }
    try InstanceStore.validateDataSize(dataSizeGiB)
    if let renderer {
      for name in [
        "lib64/libgfxstream_backend.dylib", "lib64/vulkan/libvulkan.dylib",
        "lib64/vulkan/libMoltenVK.dylib", "lib64/vulkan/MoltenVK_icd.json",
      ] {
        let file = renderer.appending(path: name)
        guard files.isReadableFile(atPath: file.path),
          let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          info.isRegularFile == true, (info.fileSize ?? 0) > 0
        else {
          throw PlayerError("The renderer folder is missing \(name).")
        }
      }
    }
    let system = ProcessInfo.processInfo
    guard let maximum = Self.maximumCPUs else {
      throw PlayerError("This Mac does not support the Apple Silicon hypervisor.")
    }
    guard cpus > 0, cpus <= maximum else {
      throw PlayerError(
        "The hypervisor supports between 1 and \(maximum) virtual CPUs on this Mac.")
    }
    let memory = system.physicalMemory >> 20
    guard memoryMiB > 0, memoryMiB <= memory else {
      throw PlayerError(
        "Choose a positive memory size within this Mac's \(memory) MiB of physical memory.")
    }
    // The engine maps RAM at 2 GiB and the GPU's 64-bit PCI window at 32 GiB.
    if renderer != nil, memoryMiB > 30 * 1024 {
      throw PlayerError("The GPU engine supports up to 30,720 MiB of guest memory.")
    }
    guard (64...8192).contains(displayWidth), (64...8192).contains(displayHeight),
      (24...240).contains(refreshRate)
    else {
      throw PlayerError("The engine accepts 64 to 8192 pixels per side and 24 to 240 Hz.")
    }
  }

  // Android 17 Cuttlefish's first-stage fstab also needs the chained vbmeta partitions.
  private static let imageNames = [
    "boot.img", "init_boot.img", "vendor_boot.img", "super.img", "userdata.img",
    "vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img",
  ]

  /// Hold SessionLock throughout. Snapshotting a new build reads every image.
  public func prepare(cameraAuthorized: Bool = false) throws -> RuntimePlan {
    try validate()
    try PlayerPaths.privateDirectory(PlayerPaths.support)
    if mode == .attach, let activeRuntime {
      return RuntimePlan(runtime: activeRuntime, selection: nil, process: nil, camera: nil, identity: nil)
    }
    guard let images, let executable else { throw PlayerError("The engine is not configured.") }
    let selected = try instanceStore.resolve(
      source: images, names: Self.imageNames, selection: selection, dataSizeGiB: dataSizeGiB)
    try Task.checkCancellation()
    let instance = instanceStore.directory(for: selected)
    let snapshot = instance.appending(path: "Images", directoryHint: .isDirectory)
    let process = Process()
    process.executableURL = executable
    process.currentDirectoryURL = instance
    if renderer != nil {
      // avo-vmm prunes stale cache keys. Never let it touch another app's cache.
      let cache = URL.cachesDirectory.appending(
        path: "org.local.emulatte/GPU", directoryHint: .isDirectory)
      try PlayerPaths.privateDirectory(cache)
      var environment = ProcessInfo.processInfo.environment
      environment["AVO_GPU_CACHE_DIR"] = cache.path
      process.environment = environment
    }
    // Keep even the longest hybrid vsock name below Darwin's 104-byte sun_path.
    var template = FileManager.default.temporaryDirectory.appending(path: "ap.XXXXXX").path
      .utf8CString
    guard
      let runtime = template.withUnsafeMutableBufferPointer({ chars -> URL? in
        guard let directory = mkdtemp(chars.baseAddress!) else { return nil }
        return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
      })
    else { throw PlayerError("Could not create a private socket folder.") }
    guard runtime.appending(path: "vsock.sock_4294967295").path.utf8.count < 104 else {
      try? FileManager.default.removeItem(at: runtime)
      throw PlayerError("This Mac's temporary folder path is too long for Unix sockets.")
    }
    var arguments = [
      "cuttlefish", snapshot.path, "--runtime", runtime.path, "--instance", instance.path,
      "--data-size-gib", String(selected.dataSizeGiB),
      "--cpus", String(cpus), "--mem", String(memoryMiB),
      "--display", "\(displayWidth)x\(displayHeight)", "--refresh-rate", String(refreshRate),
      "--no-microphone", "--exit-on-reboot",
    ]
    if let renderer {
      arguments += ["--gpu", "gfxstream", "--gfxstream-dir", renderer.path]
    }
    let camera = CameraSettings.bootCamera(
      for: selected.id, authorized: cameraAuthorized, defaults: .standard, gate: CameraGate())
    if let camera { arguments += ["--cameras", camera.rawValue] }
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    return RuntimePlan(
      runtime: runtime, selection: selected, process: process, camera: camera,
      identity: EngineIdentity.read(from: executable))
  }
}

public struct RuntimePlan: Sendable {
  public let runtime: URL
  public let selection: InstanceSelection?
  public var instance: URL? { selection.map(instanceStore.directory(for:)) }
  public let process: Process?
  public let camera: EngineCamera?
  public let identity: EngineIdentity?
  public var controlPath: String { runtime.appending(path: "control.sock").path }

  public func cleanUp() {
    guard let process, !process.isRunning else { return }
    try? FileManager.default.removeItem(at: runtime)
  }
}
