#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import EngineClient
import Foundation

#if os(Linux)
  // Foundation uses a socket pair to notice child exit. A concurrent spawn can
  // inherit the socket after scanning open descriptors and delay that notice.
  private let launchLock = NSLock()
#endif

func launchProcess(_ process: Process) throws {
  #if os(Linux)
    try launchLock.withLock { try process.run() }
  #else
    try process.run()
  #endif
}

enum EngineBinary {
  /// macOS can check a new program for a while before it lets it run. After that
  /// the engine prints one line and exits.
  static let answerTimeout = Duration.seconds(30)
  /// Both probes answer with a single line. Never accept a partial capability list.
  private static let answerBytes = 64 << 10

  /// Run only during managed startup after validation, off the main thread.
  private static func output(
    from binary: URL, argument: String, environment: [String: String]?, timeout: Duration
  ) throws -> String? {
    let process = Process()
    let output = Pipe()
    let reader = output.fileHandleForReading.fileDescriptor
    guard fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { return nil }
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    process.executableURL = binary
    process.environment = environment
    process.arguments = [argument]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try Task.checkCancellation()
    do { try launchProcess(process) } catch { return nil }
    let deadline = SuspendingClock.now + timeout
    var bytes = [UInt8](repeating: 0, count: answerBytes + 1)
    var count = 0
    do {
      while true {
        let finished = exited.wait(timeout: .now() + .milliseconds(100)) == .success
        try Task.checkCancellation()
        // A pipe can be smaller than the reply, and another program can keep
        // it open after the engine exits. Read what's there without waiting for EOF.
        while true {
          let received = bytes.withUnsafeMutableBytes {
            read(reader, $0.baseAddress! + count, $0.count - count)
          }
          if received < 0, errno == EINTR { continue }
          if received < 0, errno != EAGAIN { throw POSIXError(.EIO) }
          guard received > 0 else { break }
          count += received
          guard count <= answerBytes else {
            SetupDiagnostics.record(.oversizedReply(version: argument == "--version", limit: answerBytes))
            throw PlayerError(
              "Emulatte received a reply it couldn’t use while checking Android support. \(RuntimeLabels.restartMac)")
          }
        }
        if finished { break }
        guard SuspendingClock.now < deadline else {
          throw PlayerError(
            "Emulatte timed out while checking Android support. Quit Emulatte and open it again. If this keeps happening, reinstall Emulatte.")
        }
      }
    } catch {
      // The probe has no guest disks open. Never wait for a stuck probe to exit.
      EngineExit.signals(for: process)?(SIGKILL)
      throw error
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
    return String(decoding: bytes.prefix(count), as: UTF8.self)
  }

  static func identity(
    from binary: URL, environment: [String: String]? = nil, timeout: Duration = answerTimeout
  ) throws -> EngineIdentity? {
    try output(from: binary, argument: "--version", environment: environment, timeout: timeout)
      .flatMap(EngineIdentity.init(line:))
  }

  static func features(
    from binary: URL, environment: [String: String]? = nil, timeout: Duration = answerTimeout
  ) throws -> Set<String> {
    try output(from: binary, argument: "--features", environment: environment, timeout: timeout)
      .map(EngineQuery.capabilities) ?? []
  }
}

/// Ends an engine that may not listen.
public enum EngineExit {
  /// On SIGTERM the engine asks Android to shut down and exits within 10 seconds.
  /// One that is still there after this is stuck.
  public static let grace = Duration.seconds(15)

  /// Ask a managed engine to stop without forcing it to exit.
  public static func terminate(_ process: Process) {
    signals(for: process)?(SIGTERM)
  }

  /// Only after the user has confirmed that this managed engine may be forced to stop.
  public static func request(_ process: Process, grace: Duration = grace) {
    guard let send = signals(for: process) else { return }
    send(SIGTERM)
    // Not a task: Force Stop is for when things hang, and Swift's threads may be among them.
    _ = QueueDeadline(after: grace) { send(SIGKILL) }
  }

  #if canImport(Darwin)
    /// The audit token of `pid`, only if it is still the live child behind `process`.
    private static func identity(of process: Process, pid: pid_t) -> audit_token_t? {
      var task = mach_port_t()
      guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return nil }
      defer { mach_port_deallocate(mach_task_self_, task) }
      var token = audit_token_t()
      let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
      var count = mach_msg_type_number_t(words)
      let result = withUnsafeMutablePointer(to: &token) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: words) {
          task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
        }
      }
      guard result == KERN_SUCCESS, count == words, token.process == pid,
        EnginePeer.parent(of: pid) == getpid(), process.isRunning else { return nil }
      return token
    }
  #endif

  /// Capture the child's identity before asking it to stop. macOS checks the
  /// same PID version at each delivery, even if the child exits meanwhile.
  static func signals(for process: Process) -> (@Sendable (Int32) -> Void)? {
    guard process.isRunning else { return nil }
    let pid = process.processIdentifier
    guard pid > 1 else { return nil }
    #if canImport(Darwin)
      guard let born = EnginePeer.startTime(of: pid),
        let token = identity(of: process, pid: pid)
      else { return nil }
      return { [token] signal in
        guard process.isRunning else { return }
        var target = token
        // An exec gives the child a new identity, and the old one then reaches nobody. It keeps
        // its start time, which a process that was given the same number later does not have.
        if proc_signal_with_audittoken(&target, signal) != 0,
          EnginePeer.startTime(of: pid) == born, var current = identity(of: process, pid: pid)
        {
          _ = proc_signal_with_audittoken(&current, signal)
        }
      }
    #else
      // Linux runs the portable tests only. Check that this is still our live child.
      return { signal in
        var status = siginfo_t()
        guard waitid(P_PID, id_t(pid), &status, WEXITED | WNOHANG | WNOWAIT) == 0,
          status.si_signo == 0, process.isRunning else { return }
        kill(pid, signal)
      }
    #endif
  }
}

#if canImport(Darwin)
extension RuntimePlan {
  /// A start with an older binary invalidates the previous build's identity.
  public func recordEngineVersion() {
    guard let instance else { return }
    let file = instance.appending(path: "EngineVersion.txt")
    if let identity {
      try? Data(identity.line.utf8).write(to: file, options: .atomic)
    } else {
      _ = unlink(file.path)
    }
  }
}
#endif
