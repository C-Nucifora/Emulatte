import Synchronization

/// Passes on why launchers got no connection, but not more of the same than somebody could
/// read. Any program of this Mac user can ask, as often as it likes.
public final class FaultLog: Sendable {
  /// This many lines for each reason, and then none until `window` has passed since the first.
  public static let limit = 20
  public static let window = Duration.seconds(60)

  private struct Round {
    var start: SuspendingClock.Instant
    var written = 0
    var leftOut = 0
  }
  private let rounds = Mutex<[LinkFault: Round]>([:])
  private let now: @Sendable () -> SuspendingClock.Instant
  private let write: @Sendable (LinkFault, Int) -> Void

  /// `write` also hears how many with this reason were left out since its last line.
  public init(
    now: @escaping @Sendable () -> SuspendingClock.Instant = { .now },
    write: @escaping @Sendable (LinkFault, Int) -> Void
  ) {
    self.now = now
    self.write = write
  }

  public func report(_ fault: LinkFault) {
    let time = now()
    let leftOut = rounds.withLock { rounds -> Int? in
      var round = rounds[fault] ?? Round(start: time)
      defer { rounds[fault] = round }
      var before = 0
      if time - round.start >= Self.window {
        before = round.leftOut
        round = Round(start: time)
      }
      guard round.written < Self.limit else {
        round.leftOut += 1
        return nil
      }
      round.written += 1
      return before
    }
    if let leftOut { write(fault, leftOut) }
  }
}
