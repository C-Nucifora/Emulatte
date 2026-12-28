import Darwin
import EngineClient
import Foundation
import Hypervisor
import RecordIO

private let instanceStore = InstanceStore(support: PlayerPaths.support)

extension MachineDefaults {
  static let current = MachineDefaults(
    performanceCores: performanceCores, maximumCPUs: RuntimeConfiguration.maximumCPUs,
    memoryBytes: ProcessInfo.processInfo.physicalMemory)

  /// Zero where macOS does not say, which keeps the old number.
  private static var performanceCores: Int {
    var count: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0 ? Int(count) : 0
  }
}

public struct RuntimeConfiguration: Codable, Equatable, Sendable {
  public enum Mode: String, Codable, Sendable { case managed, attach }
  public static let standardEngineName = "avo-vmm"
  public static let developerEngineName = "avo-vmm-dev"
  public static let acceptedEngineNames: Set<String> = [standardEngineName, developerEngineName]
  public var mode: Mode = .managed
  public var executable: URL?
  /// A developer can test a signed image before its public key ships in the app.
  public var avbKey: URL?
  /// Only a different image folder selects a fresh install. A saved instance
  /// can start from its own disks without any image folder.
  public var images: URL? {
    didSet {
      if !usesImages(oldValue) { selection = nil }
    }
  }

  public func usesImages(_ folder: URL?) -> Bool {
    images?.standardizedFileURL.resolvingSymlinksInPath().path
      == folder?.standardizedFileURL.resolvingSymlinksInPath().path
  }
  /// The instance that starts. Nil makes a new one.
  public var selection: InstanceSelection?
  private var requestedStorageGB: Int?
  /// Android's total for a new instance. Older saved GiB choices described
  /// the data disk alone. Existing disks always keep the engine's size.
  public var storageGB: Int {
    get { requestedStorageGB ?? AndroidStorage.suggestedGB }
    set { requestedStorageGB = newValue }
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
  /// Follows this Mac unless a person sets another number. Setting this Mac's own number follows
  /// it again. Saved as a number either way, so an older build still opens the record.
  public var cpus = MachineDefaults.current.cpus {
    didSet { cpusChosen = cpus != MachineDefaults.current.cpus }
  }
  public var memoryMiB = MachineDefaults.current.memoryMiB {
    didSet { memoryChosen = memoryMiB != MachineDefaults.current.memoryMiB }
  }
  /// Nil in a record saved before these marks.
  private var cpusChosen: Bool?
  private var memoryChosen: Bool?
  public static var macCPUs: Int { MachineDefaults.current.cpus }
  public static var macMemoryMiB: Int { MachineDefaults.current.memoryMiB }
  public var cpusFollowMac: Bool { cpusChosen == false }
  public var memoryFollowsMac: Bool { memoryChosen == false }
  // The pinned engine's defaults. Every value is editable in the library.
  public var displayWidth = 720
  public var displayHeight = 1280
  public var refreshRate = 60

  public init() {
    cpusChosen = false
    memoryChosen = false
  }

  /// Gives a saved record this Mac's numbers where nobody chose one.
  mutating func follow(_ mac: MachineDefaults) {
    let cpu = MachineDefaults.saved(
      cpus, chosen: cpusChosen, old: MachineDefaults.oldCPUs, mac: mac.cpus)
    let memory = MachineDefaults.saved(
      memoryMiB, chosen: memoryChosen, old: MachineDefaults.oldMemoryMiB, mac: mac.memoryMiB)
    (cpus, memoryMiB) = (cpu.value, memory.value)
    // After the numbers, which mark themselves.
    (cpusChosen, memoryChosen) = (cpu.chosen, memory.chosen)
  }

  /// A test image source keeps its own settings, or the next ordinary launch would
  /// start the images it installed.
  private static func key(testing: Bool) -> String {
    testing ? "testRuntimeConfiguration" : "runtimeConfiguration"
  }

  private static func read(_ key: String, in defaults: UserDefaults) -> SavedRecord<Self> {
    .json(key, defaults: defaults,
          message: "Emulatte reset the connection, processors, memory, storage, display, engine, images, public key and graphics. Your Android instances are still there. In Android Runtime, choose your instance again and check the settings before starting Android.",
          bytes: RecordFile.small)
  }

  public static func saved(testing: Bool = false, in defaults: UserDefaults = .standard) -> Self? {
    switch read(key(testing: testing), in: defaults) {
    case .valid(var saved):
      saved.follow(.current)
      return saved
    case .damaged: return Self()
    case .missing: break
    }
    guard testing, case .valid(var settings) = read(key(testing: false), in: defaults) else { return nil }
    settings.follow(.current)
    settings.images = nil
    settings.selection = nil
    return settings
  }

  public func save(testing: Bool = false, in defaults: UserDefaults = .standard) {
    if Self.read(Self.key(testing: testing), in: defaults).canReplace,
      let data = try? JSONEncoder().encode(self), data.count <= RecordFile.small
    {
      defaults.set(data, forKey: Self.key(testing: testing))
    }
  }

  public static var availableInstanceSpaceBytes: Int64? { instanceStore.availableSpaceBytes }

  public static var maximumCPUs: Int? {
    #if arch(arm64)
      var count: UInt32 = 0
      if hv_vm_get_max_vcpu_count(&count) == HV_SUCCESS, count > 0 { return Int(count) }
    #endif
    return nil
  }

  public var isConfigured: Bool { isConfigured(with: BundledRuntime.current) }

  public func isConfigured(with bundled: BundledRuntime?) -> Bool {
    mode == .managed
      ? engine(with: bundled) != nil && (images != nil || selection != nil) : activeRuntime != nil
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
    /// False in a signed copy, which only takes the key it carries.
    let canChooseKey: Bool
    let renderer: URL?
    /// The folder to name in VK_ADD_LAYER_PATH.
    let layers: URL?
    /// Signed with Developer ID, so nothing outside the app may steer the engine.
    let isRelease: Bool
  }

  /// Validates the settings and returns what a start uses. Nil in attach mode,
  /// where the app starts nothing.
  func checkedFiles(
    bundled: BundledRuntime?, signing: any SignatureChecking, forRemoval: Bool = false
  ) throws -> Files? {
    let isRelease = try signing.appTeam() != nil
    if mode == .attach {
      guard !isRelease else { throw PlayerError(RuntimeLabels.localOnly) }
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
    if isRelease && bundled == nil { throw PlayerError(RuntimeLabels.incomplete) }
    guard let engine = engine(with: bundled) else {
      throw PlayerError("Choose a trusted, executable copy of avo-vmm or avo-vmm-dev.")
    }
    if isRelease, let bundled { try refuseReplacements(of: bundled) }
    try RuntimeChecks.engine(engine, bundled: bundled, isRelease: isRelease)
    guard forRemoval || images != nil || selection != nil else {
      throw PlayerError(isRelease ? RuntimeLabels.needsSetup : "Choose the folder containing the Android images.")
    }
    if let images, !images.isFileURL {
      throw PlayerError(RuntimeLabels(development: !isRelease).chooseFiles)
    }
    try AndroidStorage.validate(storageGB)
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
      throw PlayerError("Emulatte can’t start Android on this Mac. Use a Mac with Apple silicon that supports virtualization.")
    }
    guard cpus > 0, cpus <= maximum else {
      throw PlayerError(
        "Set \(RuntimeLabels.cpus) to a number between 1 and \(maximum) on this Mac.")
    }
    let memory = system.physicalMemory >> 20
    guard memoryMiB > 0, memoryMiB <= memory else {
      throw PlayerError(RuntimeLabels.memoryRange(maximum: memory))
    }
    // The engine maps RAM at 2 GiB and the GPU's 64-bit PCI window at 32 GiB.
    if renderer != nil, memoryMiB > MachineDefaults.graphicsMemoryMiB {
      throw PlayerError(RuntimeLabels.graphicsMemoryLimit)
    }
    guard (64...8192).contains(displayWidth), (64...8192).contains(displayHeight),
      (24...240).contains(refreshRate)
    else {
      throw PlayerError("Choose a width and height between 64 and 8,192 pixels and a refresh rate between 24 and 240 Hz.")
    }
    return Files(
      engine: engine, boot: try bootMode(engine: engine, bundled: bundled, signing: signing),
      canChooseKey: canChooseKey(bundled: bundled, signing: signing), renderer: renderer,
      layers: layers, isRelease: isRelease)
  }

  /// An existing instance never inherits the previous selection's image path.
  /// Nil images with a selection means that its disks must still be there.
  public func selecting(_ entry: InstanceEntry, source: ImageSource?) throws -> Self {
    try checkedSelection(entry, source: source).settings
  }

  /// Keep the checked folder alive across any questions about the selection.
  package func checkedSelection(_ entry: InstanceEntry, source: ImageSource?) throws
    -> (settings: Self, folder: InstanceFolder)
  {
    guard mode == .managed, let id = entry.instance else {
      throw PlayerError("Choose an Android instance that hasn't been set aside.")
    }
    var chosen = self
    chosen.images = nil
    chosen.selection = InstanceSelection(id: id)
    guard let files = try chosen.checkedFiles(bundled: BundledRuntime.current, signing: SystemSignatures())
    else { throw PlayerError(RuntimeLabels.needsSetup) }
    let folder = try InstanceFolder(entry.folder)
    let state = try InstanceTools(files: files).validateSelection(
      entry, boot: files.boot.state, canChooseKey: files.canChooseKey,
      downloaded: source?.knownReleases.first, hasSelection: selection != nil)
    try folder.check(entry.folder)
    if state.kind == .none {
      chosen.images = source?.images
      chosen.selection = InstanceSelection(id: id)
    }
    return (chosen, folder)
  }

  /// Hold SessionLock throughout. The plan also holds the instance's own lock.
  /// The engine makes a new instance's disks when it starts, so nothing here
  /// copies an image.
  /// `source` confirms images that come from its download folder.
  public func prepare(cameraAuthorized: Bool = false, source: ImageSource? = nil) throws -> RuntimePlan {
    try prepare(cameraAuthorized: cameraAuthorized, source: source, checking: nil)
  }

  package func prepare(
    cameraAuthorized: Bool, source: ImageSource?, checking folder: InstanceFolder?
  ) throws -> RuntimePlan {
    if let folder {
      guard mode == .managed, let selection else { throw PlayerError(InstanceText.changedInstance) }
      try folder.check(selection.folder)
    }
    let files = try checkedFiles(bundled: BundledRuntime.current, signing: SystemSignatures())
    try PlayerPaths.privateDirectory(PlayerPaths.support)
    if mode == .attach, let activeRuntime {
      return RuntimePlan(
        runtime: activeRuntime, selection: nil, process: nil, camera: nil, identity: nil, log: nil,
        snapshot: nil, lock: nil)
    }
    guard let files else { throw PlayerError(RuntimeLabels.needsSetup) }
    let tools = try InstanceTools(files: files)
    let features = tools.features
    try files.boot.checkEngine(identity: tools.identity, features: features)
    guard features.contains(EngineWord.instanceState) else {
      throw PlayerError(InstanceText.engineTooOld)
    }
    if let selection {
      return try plan(
        selection, images: images, files: files, tools: tools, source: source,
        cameraAuthorized: cameraAuthorized, checking: folder)
    }
    try AndroidStorage.validate(storageGB)
    let setup = try instanceStore.createForSetup(release: nil)
    var made = setup.record
    do {
      return try plan(
        InstanceSelection(id: made.id), images: images, files: files, tools: tools, source: source,
        cameraAuthorized: cameraAuthorized, checking: setup.folder
      ) { release in
        // Account only for our edit. A change to any other field prevents cleanup.
        made.release = release
      }
    } catch {
      instanceStore.discardUnstarted(made, checking: setup.folder)
      throw error
    }
  }

  private func plan(
    _ selected: InstanceSelection, images: URL?, files: Files, tools: InstanceTools,
    source: ImageSource?, cameraAuthorized: Bool, checking folder: InstanceFolder?,
    recorded: (InstanceRecord.Release?) -> Void = { _ in }
  ) throws -> RuntimePlan {
    let features = tools.features
    try Task.checkCancellation()
    // Take the lock before asking which disks will start. Otherwise an update
    // could change them between the state check and the launch.
    let instance = instanceStore.directory(selected.id)
    let lock = try InstanceLock(folder: instance, checking: folder)
    var snapshot = try tools.snapshot(
      of: selected.id, known: source?.knownReleases(for: selected.id) ?? [], holding: lock,
      missingDisks: images == nil ? .refuse : (folder == nil ? .ask : .inspect))
    guard !snapshot.inUse else { throw InstanceStore.engineBusy }
    try tools.checkOrigin(of: selected.id, snapshot.state)
    if let message = InstanceText.cannotStart(snapshot.state.kind, leftover: snapshot.state.leftover) {
      throw PlayerError(
        message, damagedInstance: InstanceRecovery(snapshot.state.kind) == nil ? instance : nil,
        offersRemoval: InstanceText.offersRemoval(snapshot.state.kind))
    }
    if let made = snapshot.state.boot,
      let message = InstanceText.otherBoot(
        made: made, now: files.boot.state, canChooseKey: files.canChooseKey)
    {
      throw PlayerError(message, damagedInstance: instance)
    }
    var first: [String] = []
    var install: (images: URL, disk: AndroidStorage)?
    if snapshot.state.kind == .none {
      // Only a first start reads the images, the label and the size.
      guard let images else {
        throw PlayerError(
          "Emulatte can’t find the Android system files. \(RuntimeLabels(development: !files.isRelease).chooseFiles)")
      }
      try InstanceEngine.requireImages(in: images, canDownload: source?.images.path == images.path)
      let release = try ImageSource.release(of: images, source: source)
      if let expected = snapshot.record.release, release?.identity != expected.identity {
        throw PlayerError(
          "The Android download changed before the first start. Check for updates again in \(RuntimeLabels.page).")
      }
      let disk = try AndroidStorage(totalGB: storageGB, systemBytes: SystemImageSize.read(in: images))
      install = (images, disk)
      try Task.checkCancellation()
      try lock.directory.check(instance)
      snapshot = try tools.willInstall(
        release.map { InstanceRecord.Release($0) }, in: snapshot, checking: lock.directory)
      recorded(snapshot.record.release)
      if let label = InstanceEngine.label(release?.identity) { first = ["--label", label] }
    }
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = files.engine
    process.currentDirectoryURL = instance
    var environment = tools.engine.environment
    if files.renderer != nil {
      // avo-vmm prunes stale cache keys. Never let it touch another app's cache.
      let cache = PlayerData.current.gpu
      try PlayerPaths.privateDirectory(cache)
      environment = try RuntimeChecks.engineEnvironment(
        environment, cache: cache, layers: files.layers)
    }
    process.environment = environment
    PlayerData.current.removeDeadRuntimes()
    // Keep even the longest hybrid vsock name below Darwin's 104-byte sun_path.
    var template = PlayerData.current.runtimeTemplate.path.utf8CString
    guard
      let runtime = template.withUnsafeMutableBufferPointer({ chars -> URL? in
        guard let directory = mkdtemp(chars.baseAddress!) else { return nil }
        return URL(fileURLWithPath: String(cString: directory), isDirectory: true)
      })
    else { throw PlayerError("Emulatte couldn’t create the temporary folder it needs to start Android. Restart your Mac and try again.") }
    guard runtime.appending(path: "vsock.sock_4294967295").path.utf8.count < 104 else {
      try? FileManager.default.removeItem(at: runtime)
      SetupDiagnostics.record(.temporaryPathTooLong)
      throw PlayerError("The path to this Mac’s temporary folder is too long to start Android. \(RuntimeLabels.restartMac)")
    }
    // The engine still requires IMAGES on restart. This fresh runtime has no
    // images, so it can't reinstall if the disks disappear after state returned.
    let images = install?.images ?? runtime
    // The command also takes a positive GiB count on restarts. The engine
    // ignores it then, even for an old disk with no reported length.
    let dataSizeGiB = install?.disk.dataGiB ?? max(1, (snapshot.state.dataSize ?? 0) >> 30)
    var arguments = [
      "cuttlefish", images.path, "--runtime", runtime.path, "--instance", instance.path,
      "--data-size-gib", String(dataSizeGiB),
      "--cpus", String(cpus), "--mem", String(memoryMiB),
      "--display", "\(displayWidth)x\(displayHeight)", "--refresh-rate", String(refreshRate),
      "--no-microphone", "--exit-on-reboot",
    ] + first
    if let renderer = files.renderer {
      arguments += ["--gpu", "gfxstream", "--gfxstream-dir", renderer.path]
    }
    let log: EngineLog
    let mark: RuntimeMark
    do {
      try InstanceEngine.checkRuntime(runtime, outside: instance)
      mark = try RuntimeMark(in: runtime)
      arguments += try files.boot.arguments(in: runtime)
      try lock.directory.check(instance)
      log = try EngineLog(folder: instance)
      let output = try log.handle()
      if let diagnostic = install?.disk.diagnostic {
        try? output.write(contentsOf: Data((diagnostic + "\n").utf8))
      }
      process.standardOutput = output
      process.standardError = output
    } catch {
      try? FileManager.default.removeItem(at: runtime)
      throw error
    }
    let options = RuntimeGates.bootOptions(
      for: selected.id, engine: features, cameraAuthorized: cameraAuthorized,
      imageIdentity: snapshot.imageIdentity, pending: snapshot.state.kind == .pending)
    var channel: EngineChannel?
    var engineEnd: OwnedDescriptor?
    if features.contains(EngineWord.passedConnections) {
      do {
        let made = try EngineChannel.make()
        channel = made.channel
        engineEnd = made.engineEnd
      } catch {
        try? FileManager.default.removeItem(at: runtime)
        throw error
      }
      arguments.append("--connections-stdin")
    }
    process.arguments = arguments + options.arguments
    process.standardInput = engineEnd.map {
      FileHandle(fileDescriptor: $0.descriptor, closeOnDealloc: false)
    } ?? FileHandle.nullDevice
    return RuntimePlan(
      runtime: runtime, selection: selected, process: process, camera: options.camera,
      identity: tools.identity, log: log, snapshot: snapshot, lock: lock, mark: mark,
      channel: channel, engineEnd: engineEnd)
  }
}

public struct RuntimePlan: Sendable {
  public let runtime: URL
  public let selection: InstanceSelection?
  public var instance: URL? { selection.map { instanceStore.directory($0.id) } }
  public let process: Process?
  public let camera: EngineCamera?
  public let identity: EngineIdentity?
  public let log: EngineLog?
  /// The instance as it was right before this start.
  public let snapshot: InstanceSnapshot?
  /// Released by cleanUp once the engine exits.
  let lock: InstanceLock?
  /// Tells the next start that the runtime folder is in use.
  var mark: RuntimeMark?
  /// The only way to an engine that has no named sockets.
  public var channel: EngineChannel?
  /// The engine's end of the channel, until it has started.
  var engineEnd: OwnedDescriptor?
  public var route: EngineRoute { channel.map { .passed($0) } ?? .runtime(runtime.path) }

  /// Starts the engine and lets go of its end of the channel. While a copy of
  /// that is open here, nobody would notice that the engine has gone.
  public func run() throws {
    guard let process else { return }
    defer { if let end = engineEnd?.take() { close(end) } }
    if let instance { try lock?.directory.check(instance) }
    try process.run()
  }

  public func cleanUp() {
    guard let process, !process.isRunning else { return }
    channel?.close()
    lock?.unlock()
    try? FileManager.default.removeItem(at: runtime)
  }
}
