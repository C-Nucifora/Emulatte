import Darwin
import EngineClient
import Foundation

extension EngineIdentity {
  /// Run only during managed startup after validation, off the main thread.
  static func read(from binary: URL) -> EngineIdentity? {
    let process = Process()
    let output = Pipe()
    process.executableURL = binary
    process.arguments = ["--version"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      let data = try output.fileHandleForReading.readToEnd() ?? Data()
      process.waitUntilExit()
      guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
      return EngineIdentity(line: String(decoding: data, as: UTF8.self))
    } catch { return nil }
  }
}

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
