#if canImport(Darwin)
  import Darwin
#endif
import EngineClient
import Foundation

enum EngineBinary {
  /// Run only during managed startup after validation, off the main thread.
  private static func output(from binary: URL, argument: String) -> String? {
    let process = Process()
    let output = Pipe()
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    process.executableURL = binary
    process.arguments = [argument]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      // An engine that never answers must not hold up Cancel. The answer is one
      // line, which fits in the pipe.
      while exited.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
        guard Task.isCancelled else { continue }
        kill(process.processIdentifier, SIGKILL)
        exited.wait()
        return nil
      }
      let data = try output.fileHandleForReading.readToEnd() ?? Data()
      guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
      return String(decoding: data, as: UTF8.self)
    } catch { return nil }
  }

  static func identity(from binary: URL) -> EngineIdentity? {
    guard let line = output(from: binary, argument: "--version") else { return nil }
    return EngineIdentity(line: line)
  }

  static func features(from binary: URL) -> Set<String> {
    guard let line = output(from: binary, argument: "--features") else { return [] }
    return EngineQuery.capabilities(line)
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
