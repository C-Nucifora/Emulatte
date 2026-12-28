#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation

/// Runs the engine's commands that don't start Android: `state`, `update`,
/// `update --revert` and `adopt`. Call it off the main thread.
public struct InstanceEngine: Sendable {
  /// The temporary directory can be redirected, including through a link.
  static func checkRuntime(_ runtime: URL, outside instance: URL) throws {
    func failure() -> PlayerError {
      SetupDiagnostics.record(.temporaryFolderInsideInstance)
      return PlayerError("Emulatte can’t verify that its temporary folder is outside this Android instance. \(RuntimeLabels.restartMac)")
    }
    // Keep physical paths. Foundation can shorten /private/var to the /var symlink.
    func resolved(_ url: URL) throws -> String {
      guard let path = realpath(url.path, nil) else { throw failure() }
      defer { free(path) }
      guard let name = String(validatingCString: path) else { throw failure() }
      return name
    }
    func identity(_ path: String) throws -> (dev_t, ino_t) {
      var info = stat()
      guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw failure() }
      return (info.st_dev, info.st_ino)
    }
    // APFS can expose the same directory under different names.
    let forbidden = try identity(resolved(instance))
    var folder = try resolved(runtime)
    while true {
      guard try identity(folder) != forbidden else { throw failure() }
      if folder == "/" { return }
      folder = (folder as NSString).deletingLastPathComponent
    }
  }

  /// The system disks copied together at first start and on each update.
  static let systemImages = [
    "boot.img", "init_boot.img", "vendor_boot.img", "super.img", "vbmeta.img",
    "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img",
  ]

  static func requireImages(in folder: URL, canDownload: Bool = false) throws {
    let missing = systemImages.filter { name in
      var info = stat()
      return lstat(folder.appending(path: name).path, &info) != 0
        || info.st_mode & S_IFMT != S_IFREG || info.st_size == 0
    }
    guard missing.isEmpty else {
      let action = canDownload
        ? "In \(RuntimeLabels.page), download Android again."
        : "In \(RuntimeLabels.page), choose a folder with all eight system files."
      var directory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory), directory.boolValue else {
        throw PlayerError("Emulatte can’t find the folder with the Android system files. \(action)")
      }
      throw PlayerError(
        "Android system files are missing or damaged (\(missing.joined(separator: ", "))). \(action)")
    }
  }

  /// `state` takes no lock and starts nothing, so an answer comes at once. An
  /// engine that hangs must not hold up the app.
  /// The 10 s is a guess.
  public static let stateTimeout = Duration.seconds(10)
  /// How long a cancelled command has to end by itself.
  public static let endGrace = Duration.seconds(5)
  /// How much of a command's output the app keeps.
  /// `state` answers in one line, and removal refuses anything beside it. Other commands' tails go
  /// to the log. 64 KiB is a guess with room to spare.
  static let outputBytes = 64 << 10

  public let binary: URL
  let environment: [String: String]

  public init(binary: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
    self.binary = binary
    self.environment = environment
  }

  struct Output {
    let status: Int32
    let output: String
    let errors: String

    var lastError: String? {
      errors.split(whereSeparator: \.isNewline).last { $0.hasPrefix("error:") }.map(String.init)
    }
  }

  /// What the engine says about the instance. It works while the engine runs.
  public func state(of instance: URL) throws -> InstanceState {
    let result = try run(["state", "--instance", instance.path], timeout: Self.stateTimeout)
    guard result.status == 0 else {
      throw PlayerError(
        "Emulatte couldn’t check this Android instance. Its folder must belong to this Mac account. Click Show in Finder and check that only this account can open the folder.")
    }
    let line = result.output.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    do {
      return try InstanceState(line: line)
    } catch {
      throw PlayerError(
        "Emulatte couldn’t read the status of this Android instance. Update Emulatte or reinstall it.")
    }
  }

  func removalState(of instance: URL, features: Set<String>) throws -> InstanceState {
    let result: Output
    do {
      result = try run(["state", "--instance", instance.path], timeout: Self.stateTimeout)
    } catch {
      throw PlayerError(InstanceText.cannotCheckRemoval)
    }
    return try InstanceState.forRemoval(result, features: features)
  }

  /// Makes the update. Nil means that it waits now. Whatever comes back, and
  /// also after a cancellation, `state` says what is true.
  public func update(
    images: URL, instance: URL, key: URL, label: String?, minimumRollback: Int? = nil
  ) throws -> EngineRefusal? {
    var arguments = ["update", images.path, "--instance", instance.path]
      + BootMode.arguments(key: key, minimumRollback: minimumRollback)
    if let label { arguments += ["--label", label] }
    return try change(arguments, title: "update", instance: instance)
  }

  /// For an automatic revert the engine checks the disk number and start marker
  /// again while holding vm.lock. Never retry a refusal without the guard.
  public func revert(
    instance: URL, key: URL, minimumRollback: Int? = nil, ifUnstarted: Int? = nil
  ) throws -> EngineRefusal? {
    var arguments = ["update", "--revert", "--instance", instance.path]
      + BootMode.arguments(key: key, minimumRollback: minimumRollback)
    if let ifUnstarted { arguments += ["--if-unstarted", String(ifUnstarted)] }
    return try change(arguments, title: "update --revert", instance: instance)
  }

  /// Puts the folders on record as they are. Only after a person said so. The
  /// developer engine takes no key.
  func adopt(instance: URL, key: URL?, copy: Bool, minimumRollback: Int? = nil) throws -> EngineRefusal? {
    var arguments = ["adopt", "--instance", instance.path]
    if copy { arguments.append("--copy") }
    if let key { arguments += BootMode.arguments(key: key, minimumRollback: minimumRollback) }
    let result = try run(arguments, timeout: nil)
    let refusal = result.status == 0 ? nil : EngineRefusal(status: result.status, lastError: result.lastError)
    // The output can name folders and digests, so only the answer and the end are kept.
    let end = ["exit \(result.status)", refusal?.word].compactMap(\.self).joined(separator: " ")
    Self.log("adopt\(copy ? " --copy" : ""), \(end)", "", in: instance)
    return refusal
  }

  /// A label is 1 to 128 characters of `A-Z a-z 0-9 . _ -`. Nil for anything else.
  public static func label(_ text: String?) -> String? {
    guard let text, (1...128).contains(text.utf8.count),
      text.utf8.allSatisfy({ byte in
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
          || byte == 46 || byte == 95 || byte == 45
      })
    else { return nil }
    return text
  }

  private func change(_ arguments: [String], title: String, instance: URL) throws -> EngineRefusal? {
    let result = try run(arguments, timeout: nil)
    Self.log("\(title), exit \(result.status)", result.output + result.errors, in: instance)
    return result.status == 0 ? nil : EngineRefusal(status: result.status, lastError: result.lastError)
  }

  /// A cancelled task ends the command with SIGTERM, which the engine allows at
  /// any time, and throws once it has gone. A command that ignores the signal
  /// is killed after `grace`.
  func run(_ arguments: [String], timeout: Duration?, grace: Duration = endGrace) throws -> Output {
    let files = FileManager.default
    let scratch = PlayerData.Scratch.engine.makeURL(in: PlayerData.current.temporary)
    try files.createDirectory(
      at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: scratch) }
    let (output, errors) = (scratch.appending(path: "out"), scratch.appending(path: "err"))
    for file in [output, errors] {
      guard files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
      else { throw PlayerError("Emulatte couldn’t create a temporary file. Check the free space on your Mac and try again.") }
    }
    let process = Process()
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    process.executableURL = binary
    process.environment = environment
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = try FileHandle(forWritingTo: output)
    process.standardError = try FileHandle(forWritingTo: errors)
    do {
      try launchProcess(process)
    } catch {
      throw PlayerError("Emulatte couldn’t run the software that starts Android. Quit Emulatte and open it again.")
    }
    let deadline = timeout.map { ContinuousClock.now + $0 }
    var cancelled = false
    var killAt: ContinuousClock.Instant?
    // Capture the child at the first signal and keep its identity through the grace period.
    lazy var send = EngineExit.signals(for: process)
    while exited.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
      if let deadline, ContinuousClock.now > deadline {
        // Only the read-only state query has a deadline. It holds no disks.
        send?(SIGKILL)
        throw PlayerError(
          "Emulatte couldn’t check this Android instance within \(timeout?.components.seconds ?? 0) seconds. Try again, or restart your Mac if this keeps happening.")
      }
      if Task.isCancelled, !cancelled {
        cancelled = true
        send?(SIGTERM)
        killAt = ContinuousClock.now + grace
      } else if let time = killAt, ContinuousClock.now > time {
        // A crash leaves the instance in one state or the other, so this is safe too.
        send?(SIGKILL)
        killAt = nil
      }
    }
    if cancelled { throw CancellationError() }
    // A signal is not one of the engine's exit codes.
    let status = process.terminationReason == .exit ? process.terminationStatus : -1
    return Output(status: status, output: Self.tail(of: output), errors: Self.tail(of: errors))
  }

  private static func tail(of file: URL) -> String {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
    defer { try? handle.close() }
    let size = (try? handle.seekToEnd()) ?? 0
    try? handle.seek(toOffset: size > UInt64(outputBytes) ? size - UInt64(outputBytes) : 0)
    return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
  }

  /// Keeps what an update printed beside the engine's own output, for diagnostics.
  private static func log(_ title: String, _ text: String, in instance: URL) {
    let path = instance.appending(path: "engine.log").path
    let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    let entry = "\n=== Emulatte ran avo-vmm \(title) \(Date.now.ISO8601Format()) ===\n\(text)"
    try? handle.write(contentsOf: Data(entry.utf8))
  }
}
