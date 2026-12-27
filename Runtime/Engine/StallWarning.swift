import Foundation

/// What the library says while the engine leaves an operation without an answer. It
/// shares one line with every other error, and must not touch those.
public struct StallWarning: Sendable {
  public enum Change: Equatable, Sendable {
    case none, show(String), clear
  }

  private var session: UUID?
  private var text: String?

  public init() {}

  /// Only news of this session counts from now on.
  public mutating func begin(_ session: UUID) { self = StallWarning(session: session) }

  private init(session: UUID) { self.session = session }

  /// `operation` is the oldest that is overdue, or nil if there is none. `error` is
  /// what the library shows now.
  public mutating func report(
    _ operation: AnswerWatch.Operation?, in session: UUID, over error: String?
  ) -> Change {
    guard session == self.session else { return .none }
    let old = text
    text = operation?.overdueText
    if let text { return .show(text) }
    return old != nil && error == old ? .clear : .none
  }

  /// Android stops or has ended, so nobody waits for an answer. News that is still
  /// on its way comes too late.
  public mutating func end(over error: String?) -> Change {
    defer { self = StallWarning() }
    return text != nil && error == text ? .clear : .none
  }
}
