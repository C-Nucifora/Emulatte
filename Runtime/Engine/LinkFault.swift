/// Why a launcher got no link, or why the manager ended it. The words go to the system log
/// for anyone to read, so they are fixed and name nobody.
public enum LinkFault: String, Sendable {
  case noBundle = "macOS names no running app for the process"
  case notOurs = "its files, place or signature are not those of a launcher"
  case otherAndroid = "it belongs to another Android"
  case notAnswered = "this program does not answer such a request"
  case noSocket = "the manager could not make or fill the connection"
  case newerLink = "the same launcher has asked again"
  case launcherGone = "the launcher had gone before the answer"
  case linkEnded = "its link ended before the answer"
  case androidStopped = "this run of Android is over"
  case brokenRules = "it sent something that no launcher sends"
  case notReading = "it did not read what the manager sent"
  case failed = "the connection failed"
  case unexplained = "no reason was given"

  /// Nil if the launcher left, or if the manager closed the link and has said why.
  init?(_ end: EngineError) {
    switch end {
    case .disconnected, .closed: return nil
    case .protocolViolation: self = .brokenRules
    case .noReply: self = .notReading
    default: self = .failed
    }
  }
}
