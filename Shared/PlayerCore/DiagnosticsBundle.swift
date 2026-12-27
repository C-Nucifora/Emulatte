import Darwin
import EngineClient
import Foundation
import RecordIO
import SystemConfiguration

/// Inputs are snapshots. Collecting never prepares an instance or launches the engine.
public struct DiagnosticsBundle: Sendable {
  public static let logBytes = 512 * 1024
  public static let requestTimeout: Duration = .seconds(1)
  static let androidLogTimeout: Duration = .seconds(60)
  public static let releaseNotice = """
    When available, the zip lists the current and pending Android versions, release IDs and sequence numbers, build fingerprints, signing key hashes, security patch dates and rollback indexes. It also records the last release you or Emulatte went back from and when.
    """
  public static let androidLogNotice = """
    The zip skips the continuous logs in the instance folder (logcat.log and logcat.1.log) because they can contain private app data. It includes up to five minutes of Android logs only if you tick the box and approve Android's prompt. Android remembers your answer for one minute.
    """
  public static let crashCount = 5
  public static let crashBytes = 4 * 1024 * 1024

  public struct Display: Codable, Sendable {
    let width: Int
    let height: Int
    let scale: Double
    let maximumHz: Int

    public init(width: Int, height: Int, scale: Double, maximumHz: Int) {
      self.width = width
      self.height = height
      self.scale = scale
      self.maximumHz = maximumHz
    }
  }

  public private(set) var androidLog: Data?
  private var requestedAndroidLog = false
  private var androidLogError: GuestError?

  public var androidLogUnavailable: String {
    let reason = androidLogError?.errorDescription
      ?? "Check that Android is running and unlocked, and allow access if asked. Older images cannot share logs."
    return reason + " You can still save the other diagnostics."
  }

  /// Read files only. Connect to neither the engine nor Android.
  public var filesOnly = false
  public var includeApps = false
  public var includeCrashes = false
  public var displays: [Display] = []
  public var phase: String?
  public var bootTime: Duration?
  public var graphics: String?
  public var apps: [GuestApp]?
  public var runtime: URL?
  /// The app's own way to an engine that has no named sockets.
  public var passedRoute: EngineRoute?
  /// From the app, for a process that can't reach the engine itself.
  public var report: EngineReport?
  /// Why there is no report, for the manifest.
  public var reportProblem: EngineReport.Problem?
  /// Whether Android keeps each app window to its own display. Nil if unknown.
  public var isolatesWindows: Bool?
  /// Nil if this may only read files, and also if the running app didn't answer. It can
  /// have refused, and then nobody else may be asked in its place.
  private var route: EngineRoute? {
    guard !filesOnly, reportProblem == nil else { return nil }
    return passedRoute ?? runtime.map { .runtime($0.path) }
  }
  private let settings: RuntimeConfiguration
  private let disk: AndroidStorage.DataDisk
  private let setup = SetupDiagnostics.snapshot
  var support = PlayerPaths.support
  var bundled = BundledRuntime.current
  /// A test sets this to end a wait itself. Without it a queue counts the time.
  var wait: (@Sendable (Duration) async throws -> Void)?
  var reports = URL.libraryDirectory.appending(path: "Logs/DiagnosticReports")

  public init(settings: RuntimeConfiguration, snapshot: InstanceSnapshot? = nil) {
    self.init(
      settings: settings,
      disk: AndroidStorage.disk(selected: settings.selection?.id, snapshot: snapshot, activity: .idle))
  }

  package init(settings: RuntimeConfiguration, disk: AndroidStorage.DataDisk) {
    self.settings = settings
    self.disk = settings.mode == .managed ? disk : .unavailable
    runtime = settings.mode == .attach ? settings.activeRuntime : nil
  }

  private var instance: URL? {
    if settings.mode == .attach { return runtime }
    return settings.selection.map { InstanceStore(support: support).directory($0.id) }
  }

  /// Only the diagnostics sheet calls this. Save exactly what the person reviewed.
  public func collectingAndroidLog() async -> Self {
    var bundle = self
    bundle.requestedAndroidLog = true
    bundle.androidLog = nil
    bundle.androidLogError = nil
    guard let route else { return bundle }
    let files = GuestFiles(route: route)
    let reply: Result<String, GuestError>? = await sample(timeout: Self.androidLogTimeout) { output in
      do {
        let text = try await files.diagnosticLog()
        output.yield(.success(text))
      } catch GuestError.logCooldown {
        output.yield(.failure(.logCooldown))
      } catch {
        // Other failures use the general advice. Never display arbitrary guest text.
      }
    }
    switch reply {
    case .failure(let error): bundle.androidLogError = error
    case nil: break
    case .success(let text):
      let safe = Self.redact(text, includeApps: includeApps, excludePaths: true, android: true)
      let bytes = Self.completeLines(Data(safe.utf8), limit: Self.logBytes)
      if !bytes.isEmpty { bundle.androidLog = bytes }
    }
    return bundle
  }

  /// Always zip a fresh private folder. Updating a previous zip would retain old opt-ins.
  /// A save panel asks before replacing a file, so only other callers pass false.
  public func save(to destination: URL, replacing: Bool = true) async throws {
    let files = FileManager.default
    // Unlike fileExists, this also sees a link that leads nowhere.
    func refuseExisting() throws {
      guard (try? files.attributesOfItem(atPath: destination.path)) != nil else { return }
      throw PlayerError(
        "\(destination.lastPathComponent) already exists. Choose another name, or add --replace to replace it.")
    }
    if !replacing { try refuseExisting() }
    let root = PlayerData.Scratch.diagnostics.makeURL(in: PlayerData.current.temporary)
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    let folder = root.appending(path: "Diagnostics", directoryHint: .isDirectory)
    try await collect(in: folder)

    let archive = root.appending(path: "Diagnostics.zip")
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = folder
    zip.environment = [:]
    let names = try files.contentsOfDirectory(atPath: folder.path)
    zip.arguments = ["-q", "-X", archive.path] + names.sorted()
    try zip.run()
    zip.waitUntilExit()
    guard zip.terminationStatus == 0 else { throw PlayerError("Could not create the diagnostics zip.") }
    if !replacing { try refuseExisting() }

    // Stage on the destination volume. A replacement must never inherit wider permissions.
    let stage = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString)")
    let fd = open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      var info = stat()
      guard fchmod(fd, 0o600) == 0, fstat(fd, &info) == 0, info.st_uid == getuid(),
        info.st_mode & 0o7777 == 0o600
      else {
        throw PlayerError("Choose a location that lets only your Mac account read the diagnostics zip.")
      }
      try output.write(contentsOf: Data(contentsOf: archive, options: .mappedIfSafe))
      try output.close()
      // A file may have appeared since the check above.
      guard renamex_np(stage.path, destination.path, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    } catch {
      try? output.close()
      unlink(stage.path)
      throw error
    }
  }

  private struct Manifest: Encodable {
    let logTailBytes = DiagnosticsBundle.logBytes
    let maximumCrashReports = DiagnosticsBundle.crashCount
    let maximumCrashBytes = DiagnosticsBundle.crashBytes
    var files: [String: Int] = [:]
    var omitted = [
      "Images, disks and Android user data stay private.",
      DiagnosticsBundle.releaseNotice,
      "Clipboard, notifications and shared folders are private.",
      "Emulatte does not keep a log of the Mac app.",
      DiagnosticsBundle.androidLogNotice,
      "Logs omit partial first lines, paths and likely secrets. Review for personal data before sharing.",
    ]
  }

  func collect(in folder: URL) async throws {
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    var manifest = Manifest()
    func write(_ name: String, _ data: Data) throws {
      try data.write(to: folder.appending(path: name), options: .withoutOverwriting)
      manifest.files[name] = data.count
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    async let counters = engineStats()
    let control = await runtimeState()
    if filesOnly {
      manifest.omitted.append("The command line of this build did not ask the engine or Android.")
    } else if let reportProblem {
      manifest.omitted.append(
        "No engine counters, displays or app list from the running app: \(reportProblem.rawValue).")
    } else if control == nil {
      manifest.omitted.append("Control socket unavailable or no events within \(Self.requestTimeout).")
    }
    if bootTime == nil { manifest.omitted.append("Time to app list has not been measured here.") }
    if (isolatesWindows ?? report?.isolatesWindows) == false {
      manifest.omitted.append("This Android image can't keep each app window to its own display. A newer image can.")
    }
    if phase == nil { manifest.omitted.append("Exact phase is only available in the library.") }
    let engine = engineInfo()
    if engine.versionLine == nil { manifest.omitted.append("Engine build notice unavailable.") }
    if engine.variant == nil { manifest.omitted.append("No recorded engine variant.") }
    if settings.mode == .attach {
      manifest.omitted.append("External engine arguments and instance path are unknown. Only the socket folder is checked.")
    }
    let state = Session(
      phase: phase.map(clean) ?? control?.phase ?? "Unknown",
      timeToAppListSeconds: bootTime.map { Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 },
      configuredBackend: settings.mode == .managed
        ? (settings.rendererFolder(with: bundled) == nil ? "software" : "gfxstream") : nil,
      activeGPU: (graphics ?? control?.gpu).map(clean),
      attachedDisplays: control?.displays, diskFull: control?.diskFull)
    try write("session.json", encoder.encode(state))
    try write("host.json", encoder.encode(hostInfo()))
    let record = instanceRecord()
    try write("runtime.json", encoder.encode(configuration(record)))
    try write("engine.json", encoder.encode(engine))
    if let stats = await counters {
      try write("stats.json", encoder.encode(stats))
    } else if !filesOnly {
      manifest.omitted.append("Engine counters unavailable.")
    }

    if let record {
      let release = ReleaseNotes(
        release: record.release, waiting: record.waiting, wentBack: record.wentBack)
      encoder.dateEncodingStrategy = .iso8601
      try write("release.json", encoder.encode(release))
    } else {
      manifest.omitted.append("No readable record of this instance's Android release.")
    }

    if let androidLog {
      try write("android.log", androidLog)
    } else if requestedAndroidLog {
      manifest.omitted.append("Android log unavailable. No complete log remained after collection and filtering.")
    } else {
      manifest.omitted.append("Android log not requested.")
    }

    // Development images may leave continuous logcat files on disk. Never copy them.
    for log in ["kernel", "console", "avo-vmm", "engine"] {
      for name in ["\(log).log", "\(log).1.log"] {
        guard let instance, let tail = Self.read(instance.appending(path: name), tail: true) else {
          manifest.omitted.append("\(name) is missing or unreadable.")
          continue
        }
        if tail.truncated { manifest.omitted.append("\(name) exceeded the log tail limit.") }
        let text = clean(String(decoding: tail.data, as: UTF8.self))
        // Replacements and invalid UTF-8 can make the result larger than the input.
        try write(name, Self.completeLines(Data(text.utf8), limit: Self.logBytes))
      }
    }

    if includeApps {
      if let list = await appList() {
        let packages = Set(list.map { clean($0.package) }.filter { !$0.isEmpty })
        try write("packages.json", encoder.encode(packages.sorted()))
      } else if !filesOnly {
        manifest.omitted.append("App list unavailable or timed out after \(Self.requestTimeout).")
      }
    } else {
      manifest.omitted.append("App list not requested. Log lines that name apps, websites or files are left out.")
    }
    if includeCrashes {
      let matches = recentReports()
      if matches.isEmpty { manifest.omitted.append("No matching crash reports found.") }
      if matches.count > Self.crashCount {
        manifest.omitted.append("Only the newest \(Self.crashCount) crash reports are included.")
      }
      manifest.omitted.append("Crash reports exclude paths and free-form metadata. A UUID in them names a build of a file, not this Mac.")
      for (index, match) in matches.prefix(Self.crashCount).enumerated() {
        let name = "\(match.process)-\(index + 1).txt"
        guard let data = Self.read(match.url, limit: Self.crashBytes)?.data,
          let text = crashSummary(data, extension: match.url.pathExtension)
        else {
          manifest.omitted.append("\(name) unreadable, unrecognized or over the crash size limit.")
          continue
        }
        try write(name, Data(text.utf8))
      }
    } else {
      manifest.omitted.append("Crash reports were not requested.")
    }

    // Include the manifest's own size, even if adding a digit changes it.
    let name = "manifest.json"
    var data = try encoder.encode(manifest)
    while manifest.files[name] != data.count {
      manifest.files[name] = data.count
      data = try encoder.encode(manifest)
    }
    try write(name, data)
  }
}

extension DiagnosticsBundle {
  /// This reduces accidental disclosure. It cannot recognize arbitrary secrets, encodings,
  /// app-defined log formats or sensitive text split across lines. Inspect before sharing.
  static func redact(
    _ text: String, home: String = NSHomeDirectory(), user: String = NSUserName(),
    fullName: String = NSFullUserName(), computer: [String] = computerNames,
    includeApps: Bool = false, excludePaths: Bool = false, android: Bool = false
  ) -> String {
    // Whole names only. Cutting a short name out of other words would spell it out.
    let names = ([fullName, user] + computer).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
      .map { NSRegularExpression.escapedPattern(for: $0.precomposedStringWithCanonicalMapping) }
    let name = names.isEmpty ? nil : try! NSRegularExpression(
      pattern: #"(?i)(?<![\p{L}\p{N}])(?:\#(names.joined(separator: "|")))(?=['’]?s?(?![\p{L}\p{N}]))"#)
    func clean(_ raw: String) -> String? {
      var line = raw.precomposedStringWithCanonicalMapping
      if excludePaths, path.matches(line) { return nil }
      if !home.isEmpty {
        line = line.replacingOccurrences(of: home, with: "~", options: .caseInsensitive)
      }
      guard !privateLine.matches(line), !android || !androidPrivateLine.matches(line),
        includeApps || !package.matches(ownFile.replacing(line, with: " "))
      else { return nil }
      line = identifier.replacing(line, with: "<id>")
      if let name { line = name.replacing(line, with: "~") }
      return address.replacing(line, with: "<address>")
    }
    return text.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
      let line = String(raw)
      // The engine's reason can name a file. The words before it are the ones a
      // report is for, so they stay.
      guard
        let error = line.wholeMatch(
          of: /(error: (?:verified boot: [a-z0-9_]{1,64}: [a-z-]{1,32}|gpu|<instance>): )(.+)/)
      else { return clean(line) }
      return clean(String(error.1)).map { $0 + (clean(String(error.2)) ?? "<details removed>") }
    }.joined(separator: "\n")
  }

  // Instance and display IDs can also turn up without a label in log output.
  private static let identifier = try! NSRegularExpression(
    pattern: #"(?i)[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}|(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])"#)

  /// IPv4, IPv6 and MAC addresses.
  private static let address = try! NSRegularExpression(
    pattern: #"(?i)(?<![0-9])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9])|"#
      + #"(?<![0-9a-z:-])[0-9a-f]{2}(?:[:-][0-9a-f]{2}){5}(?![0-9a-z:-])|"#
      + #"(?<![0-9a-z:])(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){7}|"#
      + #"(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?::(?:[0-9a-f]{1,4}(?::[0-9a-f]{1,4}){0,6})?)(?![0-9a-z:]|\.[0-9])"#)
  private static let path = try! NSRegularExpression(
    pattern: #"(?<![\w./])/[^/\s]|\\/"#)
  private static let privateLine = try! NSRegularExpression(
    pattern: #"(?i)authorization\s*["']?\s*[:=]|bearer\s+|token|password|passwd|api[_-]?key|secret|cookie|://|"#
      + #"serial(?:[ _-]?n(?:o\b|um)|["']?\s*[:=#])|(?:hardware|platform|display|screen)[ _-]?uuid|"#
      + #"imei|imsi|iccid|\bmeid\b|android[_-]?id|ssid|"#
      + #"clipboard|clipdata|pasteboard|notif(?:y|ication)|shared[ _-]?(?:dir|folder)|avo_shared|"#
      + #"/data/|/sdcard/|/storage/|/Volumes/|/var/folders/|/Users/[^/\s]+/|@[^\s]+\."#)
  private static let androidPrivateLine = try! NSRegularExpression(
    pattern: #"(?i)account|e-?mail|phone[ _-]?(?:number|num|no\b)|msisdn|line1number|\btel:|\bsms\b|"#
      + #"credential|passcode|\bpin\s*[:=]|auth[ _-]?(?:key|code)|session[ _-]?id|advertising[ _-]?id|"#
      + #"latitude|longitude|location\[|(?:dat|extras|clip)\s*=|\bintent\s*\{|[\p{Cc}\p{Cf}]"#)
  private static let package = try! NSRegularExpression(
    pattern: #"(?i)\b[0-9_]*[a-z][a-z0-9_]*(?:\.[a-z]|(?:/[a-z][a-z0-9_]*){2})|\b(?:package|pkg|apps?)\s*[:=]"#)

  /// Names that Emulatte and the engine give their own files. They look like packages.
  private static let ownFile = try! NSRegularExpression(
    pattern: #"(?<![\w./-])(?:avb\.rollback|bootconfig\.txt|disks\.manifest|instance\.manifest|vm\.lock|"#
      + #"(?:kernel|console|logcat|avo-vmm|engine)(?:\.1)?\.log|"#
      + #"(?:boot|init_boot|vendor_boot|super|userdata|metadata|misc|frp|"#
      + #"vbmeta(?:_system|_system_dlkm|_vendor_dlkm)?)\.img)(?![\w/-]|\.\w)"#)

  private func clean(_ value: String) -> String {
    // The engine puts this folder in front of the reason it refused an instance.
    let text = instance.map {
      value.replacingOccurrences(of: "error: \($0.path): ", with: "error: <instance>: ")
    }
    return Self.redact(text ?? value, includeApps: includeApps, excludePaths: true)
  }

  /// What this Mac is called in Sharing settings, on the local network and by programs.
  static let computerNames: [String] = {
    var buffer = [CChar](repeating: 0, count: 256)
    _ = gethostname(&buffer, buffer.count - 1)
    let host = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    let names = [
      SCDynamicStoreCopyComputerName(nil, nil) as String?, SCDynamicStoreCopyLocalHostName(nil) as String?,
      host, host.split(separator: ".").first.map(String.init),
    ]
    return names.compactMap { $0 }.filter { $0 != "localhost" && $0.contains(where: \.isLetter) }
  }()

  private static func completeLines(_ data: Data, limit: Int) -> Data {
    guard data.count > limit else { return data }
    let bytes = data.suffix(limit + 1)
    guard let newline = bytes.firstIndex(of: 10) else { return Data() }
    return Data(bytes[bytes.index(after: newline)...])
  }

  /// Only open named regular files. A stale link or pipe must not redirect or block collection.
  private static func read(_ url: URL, limit: Int = logBytes, tail: Bool = false)
    -> (data: Data, truncated: Bool)?
  {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      tail || info.st_size <= limit
    else { return nil }
    let offset = max(0, info.st_size - Int64(limit + 1))
    do {
      try file.seek(toOffset: UInt64(offset))
      let data = try file.read(upToCount: limit + 1) ?? Data()
      guard tail || data.count <= limit else { return nil }
      return (completeLines(data, limit: limit), info.st_size > limit)
    } catch {
      return nil
    }
  }
}

private extension NSRegularExpression {
  func replacing(_ text: String, with template: String) -> String {
    stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
  }

  func matches(_ text: String) -> Bool {
    firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
  }
}

extension DiagnosticsBundle {
  private struct Host: Encodable {
    let version: String
    let build: String
    let macOS: String
    let model: String
    let cpu: String
    let processors: Int
    let memoryBytes: UInt64
    let displays: [Display]
  }

  /// Keep the model shared by all Macs of this type. Discard any extra hardware details.
  static func modelName(_ value: String) -> String {
    guard let model = value.firstMatch(of: /^([A-Za-z]+[0-9]+,[0-9]+)(?:\s|$)/) else { return "Unknown" }
    return String(model.1)
  }

  private func hostInfo() -> Host {
    func hardware(_ name: String) -> String {
      var size = 0
      guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "Unknown" }
      var bytes = [UInt8](repeating: 0, count: size)
      guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "Unknown" }
      return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
    let info = Bundle.main.infoDictionary
    let system = ProcessInfo.processInfo
    return Host(
      version: clean(info?["CFBundleShortVersionString"] as? String ?? "Unknown"),
      build: clean(info?["CFBundleVersion"] as? String ?? "Unknown"),
      macOS: clean(system.operatingSystemVersionString), model: Self.modelName(hardware("hw.model")),
      cpu: clean(hardware("machdep.cpu.brand_string")), processors: system.processorCount,
      memoryBytes: system.physicalMemory, displays: displays)
  }

  private struct Configuration: Encodable {
    let mode: String
    let executable: String?
    let images: String?
    let renderer: String?
    let runtime: String?
    let cpus: Int
    let memoryMiB: Int
    let storageGB: Int?
    let returnFreeSpace: Bool?
    let displayWidth: Int
    let displayHeight: Int
    let refreshRate: Int
  }

  private func configuration(_ record: InstanceRecord?) -> Configuration {
    Configuration(
      mode: settings.mode.rawValue,
      executable: settings.engine(with: bundled).map {
        let name = $0.lastPathComponent
        return RuntimeConfiguration.acceptedEngineNames.contains(name) ? name : "<engine>"
      },
      images: settings.images.map { _ in "<images>" },
      renderer: settings.rendererFolder(with: bundled).map { _ in "<renderer>" },
      runtime: runtime.map { _ in "<runtime>" },
      cpus: settings.cpus, memoryMiB: settings.memoryMiB,
      storageGB: disk == .new ? settings.storageGB : nil,
      returnFreeSpace: record?.setting("features", as: InstanceFeatures.self)?.returnFreeSpace,
      displayWidth: settings.displayWidth, displayHeight: settings.displayHeight,
      refreshRate: settings.refreshRate)
  }

  struct EngineExit: Codable {
    static let file = "EngineExit.json"
    let status: Int32
    let lastError: String?

    init(status: Int32, lastError: String?, instance: URL) {
      self.status = status
      self.lastError = Self.reason(lastError, instance: instance)
    }

    // Never persist the raw error. Keep this independent of the package list opt-in.
    static func reason(_ line: String?, instance: URL) -> String? {
      guard let line, line.hasPrefix("error:"), !line.contains(where: \.isNewline) else { return nil }
      let text = line.replacingOccurrences(of: "error: \(instance.path): ", with: "error: <instance>: ")
      let safe = DiagnosticsBundle.redact(text, excludePaths: true)
      return safe.isEmpty ? nil : safe
    }

    func save(in instance: URL) {
      let url = instance.appending(path: Self.file)
      do {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
      } catch {
        // A full disk must not make the previous exit look like this one.
        _ = unlink(url.path)
      }
    }
  }

  private struct Engine: Encodable {
    let setup: SetupDiagnostics
    var windowFailure: String?
    var currentError: String?
    var lastExit: EngineExit?
    var variant: String?
    var versionLine: String?
    var configuredArguments: [String]?
    var dataSize: Int64?

    enum CodingKeys: String, CodingKey {
      case setup, windowFailure, currentError, lastExit, variant, versionLine, configuredArguments
      case dataSize = "data-size"
    }
  }

  static func windowFailure(in runtime: URL) -> String? {
    guard let file = read(runtime.appending(path: EngineLog.windowLog)),
      let line = String(data: file.data, encoding: .utf8), !line.contains(where: \.isNewline)
    else { return nil }
    let safe = redact(line, excludePaths: true, android: true)
    return safe.isEmpty ? nil : safe
  }

  private func engineInfo() -> Engine {
    var engine = Engine(setup: setup)
    guard settings.mode == .managed else { return engine }
    if case .capacity(let bytes) = disk { engine.dataSize = bytes }
    if let runtime { engine.windowFailure = Self.windowFailure(in: runtime) }
    if let instance {
      if let data = Self.read(instance.appending(path: EngineExit.file))?.data,
        let exit = try? CheckedJSON(data, bytes: Self.logBytes).decode(EngineExit.self)
      {
        engine.lastExit = EngineExit(status: exit.status, lastError: exit.lastError, instance: instance)
      }
      if runtime != nil,
        let tail = Self.read(instance.appending(path: EngineLog.name), limit: Int(EngineLog.searchBytes), tail: true)
      {
        let line = EngineLog.lastError(in: String(decoding: tail.data, as: UTF8.self), cut: false)
        engine.currentError = EngineExit.reason(line, instance: instance)
      }
    }
    if let instance, let data = Self.read(instance.appending(path: "EngineVersion.txt"))?.data,
      let identity = EngineIdentity(line: String(decoding: data, as: UTF8.self))
    {
      engine.variant = identity.variant
      engine.versionLine = identity.line
    } else if let binary = settings.engine(with: bundled) {
      // The app treats an engine with this name as the developer engine. A start
      // records what the engine says about itself in EngineVersion.txt, read above.
      let developer = binary.lastPathComponent == RuntimeConfiguration.developerEngineName
      if developer { engine.variant = "developer" }
      let notices = developer ? "licenses-dev" : "licenses"
      // Older engines left only a build notice. Never execute a configured path to
      // inspect it. A packaged app keeps the built-in engine's notices in Resources,
      // not beside the program.
      let builtIn = bundled.flatMap {
        binary.standardizedFileURL.path == $0.engine.standardizedFileURL.path
          ? $0.engineLicenses : nil
      }
      let folder = builtIn ?? binary.deletingLastPathComponent().appending(path: notices)
      let notice = folder.appending(path: "avo/README.md")
      if let data = Self.read(notice)?.data,
        let pin = String(decoding: data, as: UTF8.self).firstMatch(of: /nizwar\/avo at ([a-f0-9]{40})/)
      {
        engine.versionLine = "avo-vmm source revision \(pin.1)"
      }
    }
    // Mirror RuntimeConfiguration.prepare without asking the engine, taking locks or making an instance.
    var arguments = [
      "cuttlefish", "Images", "--runtime", runtime == nil ? "<temporary>" : "<runtime>",
      "--instance", instance == nil ? "<unselected>" : "<instance>",
      "--data-size-gib", "<calculated at first start>", "--cpus", String(settings.cpus),
      "--mem", String(settings.memoryMiB), "--display", "\(settings.displayWidth)x\(settings.displayHeight)",
      "--refresh-rate", String(settings.refreshRate), "--no-microphone", "--exit-on-reboot",
    ]
    if settings.rendererFolder(with: bundled) != nil {
      arguments += ["--gpu", "gfxstream", "--gfxstream-dir", "<renderer>"]
    }
    engine.configuredArguments = arguments
    return engine
  }

  /// Which Android the instance runs, from the app's own record beside the
  /// engine's files. The instance's name and settings stay out.
  private struct ReleaseNotes: Encodable {
    let release: InstanceRecord.Release?
    let waiting: InstanceRecord.Release?
    let wentBack: InstanceRecord.WentBack?
  }

  private func instanceRecord() -> InstanceRecord? {
    guard settings.mode == .managed, let instance,
      let data = Self.read(instance.appending(path: InstanceRecord.fileName))?.data,
      let record = InstanceRecord.decode(data), record.id == settings.selection?.id
    else { return nil }
    return record
  }
}

extension DiagnosticsBundle {
  private struct Session: Encodable {
    let phase: String
    let timeToAppListSeconds: Double?
    let configuredBackend: String?
    let activeGPU: String?
    let attachedDisplays: [Int: String]?
    let diskFull: Bool?
  }

  /// What a running engine says. The app gives this to `--diagnostics`, which has
  /// no connection of its own.
  public struct EngineReport: Codable, Sendable {
    /// The engine's own line, parsed again by whoever reads this.
    var stats: String?
    var control: Control?
    var apps: [GuestApp]?
    var isolatesWindows: Bool?

    /// The same as for a reply from Android, whose app list is most of this. A
    /// thousand apps with very long names take less than 1 MiB.
    static let maximumBytes = 16 << 20

    init() {}

    init(
      stats: String?, control: Control?, apps: [GuestApp]?, isolatesWindows: Bool?
    ) {
      self.stats = stats
      self.control = control
      self.apps = apps
      self.isolatesWindows = isolatesWindows
    }

    public enum Problem: String, Error {
      case noAnswer = "no answer"
      case tooSlow = "reply took too long"
      case tooLarge = "reply too large"
      case tooDeep = "reply nested too deeply"
      case unreadable = "reply not readable"
    }

    /// Reads until the app closes its end, or the time is over.
    public init(
      from app: OwnedDescriptor, within time: Duration = LinkLimits.reportTransfer
    ) throws(Problem) {
      let bytes: [UInt8]
      do throws(TransferError) {
        bytes = try app.readToEnd(limit: Self.maximumBytes, within: time)
      } catch {
        throw error == .timedOut ? .tooSlow : .noAnswer
      }
      guard !bytes.isEmpty else { throw .noAnswer }
      guard bytes.count <= Self.maximumBytes else { throw .tooLarge }
      do {
        self = try CheckedJSON(Data(bytes), bytes: Self.maximumBytes).decode(Self.self)
      } catch JSONScan.Failure.tooLarge {
        // The size has passed, so this is what is left of the guard's limits.
        throw .tooDeep
      } catch {
        throw .unreadable
      }
    }
  }

  /// Asks the engine and Android. Each question has the usual time limit.
  public func engineReport() async -> EngineReport {
    async let stats = statsBody()
    async let control = runtimeState()
    async let apps = appList()
    return EngineReport(
      stats: await stats, control: await control, apps: await apps,
      isolatesWindows: isolatesWindows)
  }

  struct Control: Codable, Sendable {
    var phase: String?
    var displays: [Int: String] = [:]
    var gpu: String?
    var diskFull: Bool?
  }

  // Start the deadline before connecting. Ending the stream releases the collector even
  // if the peer never acknowledges subscribe. Cancellation closes the underlying socket.
  private func sample<Value: Sendable>(
    timeout: Duration = DiagnosticsBundle.requestTimeout,
    _ read: @escaping @Sendable (AsyncStream<Value>.Continuation) async -> Void
  ) async -> Value? {
    let (stream, output) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let timer = wait.map { wait in
      Task {
        try await wait(timeout)
        output.finish()
      }
    }
    let deadline = wait == nil ? QueueDeadline(after: timeout) { output.finish() } : nil
    let reader = Task.detached {
      await read(output)
      output.finish()
    }
    // Cancel the socket read as soon as the stream ends, even if the collector
    // cannot get a Swift thread to leave its loop yet.
    output.onTermination = { _ in reader.cancel() }
    defer {
      timer?.cancel()
      deadline?.cancel()
      reader.cancel()
    }
    var last: Value?
    for await value in stream { last = value }
    return last
  }

  private func engineStats() async -> EngineStats? {
    await statsBody().flatMap { try? EngineStats(body: $0) }
  }

  private func statsBody() async -> String? {
    if let report { return report.stats }
    guard let route else { return nil }
    return await sample { output in
      guard let control = try? EngineControl(route: route)
      else { return }
      defer { control.close() }
      if let stats = try? await control.statsBody() { output.yield(stats) }
    }
  }

  private func runtimeState() async -> Control? {
    if let report { return report.control }
    guard let route else { return nil }
    return await sample { output in
      do {
        let events = try EngineEvents(route: route)
        defer { events.close() }
        var state = Control()
        for try await event in events {
          switch event {
          case .layout(let layout):
            state.displays[layout.display] = "\(layout.width)x\(layout.height)"
          case .framesOff(let display): state.displays[display] = nil
          case .paused: state.phase = "Paused"
          case .resumed: state.phase = "Running"
          case .other(let line) where line.hasPrefix("gpu active "):
            state.gpu = String(line.dropFirst("gpu active ".count))
          case .other("disk full on"): state.diskFull = true
          case .other("disk full off"): state.diskFull = false
          default: continue
          }
          output.yield(state)
        }
      } catch {
        // Keep any layouts replayed before a disconnect.
      }
    }
  }

  private func appList() async -> [GuestApp]? {
    if let apps { return apps }
    if let report { return report.apps }
    guard let route else { return nil }
    return await sample { output in
      if let list = try? await GuestClient(route: route).list() { output.yield(list.apps) }
    }
  }
}

extension DiagnosticsBundle {
  private struct Crash {
    let process: String
    let url: URL
    let date: Date
  }

  private func recentReports() -> [Crash] {
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
    let urls = try? FileManager.default.contentsOfDirectory(
      at: reports, includingPropertiesForKeys: Array(keys))
    let processes = ["Emulatte", "PlayerLauncher", "avo-vmm-dev", "avo-vmm"]
    return (urls ?? []).compactMap { url -> Crash? in
      let name = url.deletingPathExtension().lastPathComponent
      guard ["ips", "crash"].contains(url.pathExtension),
        let process = processes.first(where: {
          name == $0 || name.hasPrefix($0 + "-") || name.hasPrefix($0 + "_")
        }),
        let info = try? url.resourceValues(forKeys: keys), info.isSymbolicLink == false,
        info.isRegularFile == true, let date = info.contentModificationDate
      else { return nil }
      return Crash(process: process, url: url, date: date)
    }.sorted { $0.date > $1.date }
  }

  /// One entry of a crash report's image list. The UUID finds the matching symbols.
  private static func imageLine(_ number: Int, _ image: [String: Any]) -> String {
    let path = image["path"] as? String ?? ""
    var name = image["name"] as? String ?? (path as NSString).lastPathComponent
    // The rules for logs would drop system names such as libnotify.dylib.
    if !["/System/", "/usr/lib/"].contains(where: { path.hasPrefix($0) }) {
      name = redact(name, includeApps: true, excludePaths: true)
    }
    let uuid = (image["uuid"] as? String).flatMap(UUID.init(uuidString:))
    let details = [name.isEmpty ? "unnamed" : name, uuid?.uuidString ?? "no UUID"]
    return "Image \(number) is " + details.joined(separator: " ")
  }

  private func crashSummary(_ data: Data, extension type: String) -> String? {
    var lines = [String]()
    var images = [String]()
    if type == "crash" {
      let text = String(decoding: data, as: UTF8.self)
      for line in text.split(whereSeparator: \.isNewline) {
        if line.hasPrefix("Exception Type:") || line.hasPrefix("Exception Codes:")
          || line.hasPrefix("Crashed Thread:") || line.hasPrefix("Date/Time:")
          || line.hasPrefix("Thread ") || line.firstMatch(of: /^\s*\d+\s+\S+\s+0x/) != nil
        {
          lines.append(String(line))
        }
      }
    } else {
      // Modern .ips files have a one-line JSON header followed by the JSON report.
      typealias Object = [String: Any]
      func object(_ bytes: Data) -> Object? {
        try? CheckedJSON(bytes, bytes: Self.crashBytes).object()
      }
      let body = data.drop { $0 != 10 }.dropFirst()
      guard let report = object(data) ?? object(Data(body)) else { return nil }
      if let date = report["captureTime"] as? String { lines.append("Captured \(date)") }
      if let exception = report["exception"] as? Object {
        for key in ["type", "signal", "codes"] {
          if let value = exception[key] as? String { lines.append("\(key) \(value)") }
        }
      }
      var used = Set<Int>()
      for (number, thread) in (report["threads"] as? [Object] ?? []).enumerated() {
        lines.append("Thread \(number)" + (thread["triggered"] as? Bool == true ? " crashed" : ""))
        for frame in thread["frames"] as? [Object] ?? [] {
          guard let image = frame["imageIndex"] as? Int, let offset = frame["imageOffset"] as? Int
          else { continue }
          used.insert(image)
          let symbol = clean(frame["symbol"] as? String ?? "")
          lines.append("Image \(image) + \(offset) \(symbol)")
        }
      }
      // Only the files a thread was in. A full list would show what else is installed.
      images = (report["usedImages"] as? [Object] ?? []).enumerated()
        .filter { used.contains($0.offset) }.map { Self.imageLine($0.offset, $0.element) }
    }
    let result = clean(lines.joined(separator: "\n"))
    return result.isEmpty ? nil : ([result] + images).joined(separator: "\n")
  }
}
