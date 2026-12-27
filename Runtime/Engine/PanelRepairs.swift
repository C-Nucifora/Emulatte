/// How often a window tries to repair its panel, and when it says that it has none.
public struct PanelRepairs: Sendable {
  public enum Outcome: Equatable, Sendable {
    /// Android has the panel at the right size.
    case listed
    case notListed
    /// Android didn't say what it has, so nothing was changed.
    case unanswered
  }
  public enum Fault: Hashable, Sendable {
    case missing
    /// An earlier repair came to its end only halfway.
    case wrongSize
  }

  /// Each try gives Android two pieces of news.
  public static let limit = 2

  private var tries: [Fault: Int] = [:]
  private var unanswered = 0

  public init() {}

  /// The number of the next try from 0, or nil after the last one.
  public func next(for fault: Fault) -> Int? {
    let done = tries[fault] ?? 0
    return done < Self.limit ? done : nil
  }

  /// A try that changed nothing leaves a missing panel as many as before. With a wrong
  /// size it counts, because the window can open like that and must not wait for ever.
  public mutating func record(_ outcome: Outcome, of fault: Fault) {
    if outcome == .unanswered, fault == .missing {
      unanswered += 1
    } else {
      tries[fault, default: 0] += 1
    }
  }

  /// Whether to tell the person. Tries that got no answer count here, because they take
  /// as long.
  public var isMissingForLong: Bool { unanswered + (tries[.missing] ?? 0) >= Self.limit }
}
