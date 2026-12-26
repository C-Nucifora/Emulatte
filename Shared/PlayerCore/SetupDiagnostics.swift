import Foundation
import Synchronization
#if canImport(OSLog)
  import OSLog
#endif

/// Setup can fail before there is an instance or an engine.log. Keep the last
/// failure of each kind in this process for the library's diagnostics snapshot.
/// Keep only categories, system error domains and numbers, never paths or replies.
struct SetupDiagnostics: Encodable, Sendable {
  private static let latest = Mutex(SetupDiagnostics())
  private var oversizedReply: String?
  private var lockError: Int32?
  private var temporaryFolder: String?
  private var installationDomain: String?
  private var installationError: Int?

  static var snapshot: Self { latest.withLock { $0 } }

  enum Failure {
    case oversizedReply(version: Bool, limit: Int)
    case sessionLock(Int32)
    case temporaryFolderInsideInstance
    case temporaryPathTooLong
    case installation(domain: String, code: Int)
  }

  static func record(_ failure: Failure) {
    let detail = latest.withLock { saved -> String in
      switch failure {
      case .oversizedReply(let version, let limit):
        let message = "\(version ? "--version" : "--features") reply exceeded \(limit) bytes"
        saved.oversizedReply = message
        return message
      case .sessionLock(let code):
        saved.lockError = code
        return "Manager.lock open failed (errno \(code))"
      case .temporaryFolderInsideInstance:
        saved.temporaryFolder = "Inside instance"
        return "Temporary folder inside instance"
      case .temporaryPathTooLong:
        saved.temporaryFolder = "Socket path too long"
        return "Socket path too long"
      case .installation(let domain, let code):
        saved.installationDomain = domain
        saved.installationError = code
        return "Installation failed (\(domain), code \(code))"
      }
    }
    #if canImport(OSLog)
      Logger(subsystem: PlayerPaths.identifier, category: "Android setup").error("\(detail, privacy: .public)")
    #else
      _ = detail
    #endif
  }
}
