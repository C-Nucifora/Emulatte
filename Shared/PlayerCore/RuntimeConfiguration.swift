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
  /// A developer can test a signed image before its public key ships in the app.
  public var avbKey: URL?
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
  private var software: Bool?
  /// Only needed where a renderer is built in. No chosen folder means that one
  /// there, so software rendering has its own switch.
  public var softwareRendering: Bool {
    get { software == true }
    set {
      software = newValue ? true : nil
      if newValue { renderer = nil }
    }
  }
  public var activeRuntime: URL?
  // The pinned engine's defaults. Every value is editable in the library.
  public var cpus = 4
  public var memoryMiB = 4096
  public var displayWidth = 720
  public var displayHeight = 1280
  public var refreshRate = 60

  public init() {}

  /// A test image source keeps its own settings, or the next ordinary launch would
  /// start the images it installed.
  private static func key(testing: Bool) -> String {
    testing ? "testRuntimeConfiguration" : "runtimeConfiguration"
  }

  public static func saved(testing: Bool = false, in defaults: UserDefaults = .standard) -> Self? {
    func read(_ key: String) -> Self? {
      defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
    if let saved = read(key(testing: testing)) { return saved }
    guard testing, var settings = read(key(testing: false)) else { return nil }
    settings.images = nil
    return settings
  }

  public func save(testing: Bool = false, in defaults: UserDefaults = .standard) {
    if let data = try? JSONEncoder().encode(self) {
      defaults.set(data, forKey: Self.key(testing: testing))
    }
  }

  public static var availableInstanceSpaceGiB: Int? { instanceStore.availableSpaceGiB }

  public static var maximumCPUs: Int? {
    #if arch(arm64)
      var count: UInt32 = 0
      if hv_vm_get_max_vcpu_count(&count) == HV_SUCCESS, count > 0 { return Int(count) }
    #endif
    return nil
  }

  public var isConfigured: Bool { isConfigured(with: BundledRuntime.current) }

  public func isConfigured(with bundled: BundledRuntime?) -> Bool {
    mode == .managed ? engine(with: bundled) != nil && images != nil : activeRuntime != nil
  }

  public func rendererFolder(with bundled: BundledRuntime?) -> URL? {
    renderer ?? (softwareRendering ? nil : bundled?.renderer)
  }

  public var isDeveloperEngine: Bool {
    mode == .managed && engine(with: BundledRuntime.current)?.lastPathComponent == Self.developerEngineName
  }

  public func validate(
    bundled: BundledRuntime? = BundledRuntime.current,
    signing: any SignatureChecking = SystemSignatures()
  ) throws {
    _ = try checkedFiles(bundled: bundled, signing: signing)
  }

  struct Files {
    let engine: URL
    let boot: BootMode
    let renderer: URL?
    /// The folder to name in VK_ADD_LAYER_PATH.
    let layers: URL?
  }

  /// Validates the settings and returns what a start uses. Nil in attach mode,
  /// where the app starts nothing.
  func checkedFiles(bundled: BundledRuntime?, signing: any SignatureChecking) throws -> Files? {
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
      return nil
    }
    guard let engine = engine(with: bundled) else {
      throw PlayerError("Choose a trusted, executable copy of avo-vmm or avo-vmm-dev.")
    }
    try RuntimeChecks.engine(engine, bundled: bundled)
    guard let images else { throw PlayerError("Choose the folder containing the Android images.") }
    guard images.isFileURL else { throw PlayerError("Choose an image folder on this Mac.") }
    try InstanceStore.validateDataSize(dataSizeGiB)
    let renderer = rendererFolder(with: bundled)
    var code = [engine]
    var layers: URL?
    if let renderer {
      code += try RuntimeChecks.renderer(renderer, bundled: bundled)
      if let layer = try RuntimeChecks.layer(for: engine, bundled: bundled) {
        layers = layer.folder
        code.append(layer.library)
      }
    }
    try RuntimeChecks.signatures(code, signing: signing)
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
    return Files(
      engine: engine, boot: try bootMode(engine: engine, bundled: bundled, signing: signing),
      renderer: renderer, layers: layers)
  }

  // Android 17 Cuttlefish's first-stage fstab also needs the chained vbmeta partitions.
  private static let imageNames = [
    "boot.img", "init_boot.img", "vendor_boot.img", "super.img", "userdata.img",
    "vbmeta.img", "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img",
  ]

  /// Hold SessionLock throughout. Snapshotting a new build reads every image.
  /// `source` confirms images that come from its download folder.
  public func prepare(cameraAuthorized: Bool = false, source: ImageSource? = nil) throws
    -> RuntimePlan
  {
    let files = try checkedFiles(bundled: BundledRuntime.current, signing: SystemSignatures())
    try PlayerPaths.privateDirectory(PlayerPaths.support)
    if mode == .attach, let activeRuntime {
      return RuntimePlan(
        runtime: activeRuntime, selection: nil, process: nil, camera: nil, identity: nil, log: nil,
        bootState: nil)
    }
    guard let images, let files else { throw PlayerError("The engine is not configured.") }
    let identity = EngineBinary.identity(from: files.engine)
    let features = EngineBinary.features(from: files.engine)
    try files.boot.checkEngine(identity: identity, features: features)
    let expected = selection == nil ? try ImageSource.identity(of: images, source: source) : nil
    let selected = try instanceStore.resolve(
      source: images, names: Self.imageNames, selection: selection, dataSizeGiB: dataSizeGiB,
      expecting: expected)
    try Task.checkCancellation()
    let instance = instanceStore.directory(for: selected)
    let bootState = files.boot.state
    try bootState.check(in: instance)
    let snapshot = instance.appending(path: "Images", directoryHint: .isDirectory)
    let process = Process()
    process.executableURL = files.engine
    process.currentDirectoryURL = instance
    let log = try EngineLog(folder: instance)
    let output = try log.handle()
    process.standardOutput = output
    process.standardError = output
    if files.renderer != nil {
      // avo-vmm prunes stale cache keys. Never let it touch another app's cache.
      let cache = URL.cachesDirectory.appending(
        path: "org.local.emulatte/GPU", directoryHint: .isDirectory)
      try PlayerPaths.privateDirectory(cache)
      process.environment = try RuntimeChecks.engineEnvironment(
        ProcessInfo.processInfo.environment, cache: cache, layers: files.layers)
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
    if let renderer = files.renderer {
      arguments += ["--gpu", "gfxstream", "--gfxstream-dir", renderer.path]
    }
    do {
      arguments += try files.boot.arguments(in: runtime)
    } catch {
      try? FileManager.default.removeItem(at: runtime)
      throw error
    }
    let options = RuntimeGates.bootOptions(
      for: selected.id, engine: features, cameraAuthorized: cameraAuthorized)
    process.arguments = arguments + options.arguments
    process.standardInput = FileHandle.nullDevice
    return RuntimePlan(
      runtime: runtime, selection: selected, process: process, camera: options.camera,
      identity: identity, log: log, bootState: bootState)
  }
}

public struct RuntimePlan: Sendable {
  public let runtime: URL
  public let selection: InstanceSelection?
  public var instance: URL? { selection.map(instanceStore.directory(for:)) }
  public let process: Process?
  public let camera: EngineCamera?
  public let identity: EngineIdentity?
  public let log: EngineLog?
  let bootState: InstanceBootState?
  public var controlPath: String { runtime.appending(path: "control.sock").path }

  /// A refused image never reaches the first app list.
  public func recordBootState() throws {
    if let instance, let bootState { try bootState.save(in: instance) }
  }

  public func cleanUp() {
    guard let process, !process.isRunning else { return }
    try? FileManager.default.removeItem(at: runtime)
  }
}
