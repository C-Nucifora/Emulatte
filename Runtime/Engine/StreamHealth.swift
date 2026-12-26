/// Tells a short gap in an event stream from one that keeps failing.
///
/// The engine can accept a connection, repeat the layout and drop it again, so
/// neither a connection nor an event proves that the stream works. Only one
/// that stays open does.
public struct StreamHealth: Sendable {
  /// How long failures may go on before the user hears about them. A restarted
  /// listener is back well within this, so a passing gap stays quiet.
  public static let patience = Duration.seconds(3)
  /// How long a connection has to last to end a run of failures.
  /// Both numbers are guesses.
  public static let steady = Duration.seconds(1)

  private var failingSince: ContinuousClock.Instant?
  private var opened: ContinuousClock.Instant?

  public init() {}

  public mutating func open(at now: ContinuousClock.Instant) { opened = now }

  /// Call when a connection ends or can't be made. Returns whether the stream
  /// has been failing for longer than `patience`.
  public mutating func fail(at now: ContinuousClock.Instant) -> Bool {
    if let opened, opened.duration(to: now) >= Self.steady { failingSince = nil }
    opened = nil
    let since = failingSince ?? now
    failingSince = since
    return since.duration(to: now) >= Self.patience
  }

  /// Call once a connection has been open for `steady`.
  public mutating func recover() { failingSince = nil }
}
