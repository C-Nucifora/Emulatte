#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation

/// Everything that can go wrong while talking to the engine.
public enum EngineError: Error, Equatable, Sendable {
  /// The command was not sent because the engine would misread it.
  case invalidCommand(String)
  /// macOS limits a Unix socket path to 103 bytes.
  case socketPathTooLong(String)
  /// Nobody answers at `path`. While the engine starts, `code` is `ENOENT`
  /// (no socket yet) or `ECONNREFUSED` (a socket left by an earlier run).
  case cannotConnect(path: String, code: Int32)
  /// Something other than the engine Emulatte started answers there.
  case untrustedPeer
  /// The engine didn't take a connection. The results are in `Docs/Design/Admission.md`.
  case connectionRefused(result: UInt8)
  /// The engine understood the connection but refused this command.
  case rejected(command: String, reason: String)
  case replyTooLarge
  /// The engine broke the protocol, so the connection was closed.
  case protocolViolation(line: String)
  /// The engine closed the connection, usually because it exited.
  case disconnected
  /// Reading or writing failed with this `errno`.
  case transport(code: Int32)
  /// The engine is still connected but did not answer this command in time.
  case noReply(command: String)
  /// `close()` was called on this side.
  case closed
}

extension EngineError: LocalizedError {
  public var errorDescription: String? {
    switch self {
    case .invalidCommand(let reason):
      "Invalid engine command: \(reason)"
    case .socketPathTooLong(let path):
      "The engine socket path is longer than 103 bytes: \(path)"
    case .cannotConnect(let path, let code):
      "Cannot connect to the engine at \(path): \(String(cString: strerror(code)))"
    case .untrustedPeer:
      "Another program is answering in place of Android's engine, so Emulatte sent it nothing. Stop Android and start it again."
    case .connectionRefused(LinkRefusal.tooMany.rawValue):
      LinkRefusal.tooManyText
    case .connectionRefused(let result):
      "The engine refused a connection with result \(result)."
    case .rejected(let command, let reason):
      "The engine refused \"\(command)\": \(reason)"
    case .replyTooLarge, .protocolViolation(line: "Reply too long"):
      "The Android engine sent more information than Emulatte could read. Restart Android and try again."
    case .protocolViolation(let line):
      "The engine sent an unexpected line: \"\(line)\""
    case .disconnected:
      "The engine closed the connection."
    case .transport(let code):
      "The engine connection failed: \(String(cString: strerror(code)))"
    case .noReply(let command):
      "The engine did not answer \"\(command)\"."
    case .closed:
      "The engine connection is closed."
    }
  }
}
