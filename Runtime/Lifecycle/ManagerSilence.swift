/// When a waiting launcher says that Emulatte isn't answering. Emulatte confirms
/// each request at once, so a slow start of Android alone doesn't count.
public struct ManagerSilence: Sendable {
  public static let limit = Duration.seconds(10)

  /// Time that the Mac sleeps doesn't count.
  private var lastHeard: SuspendingClock.Instant

  public init(at now: SuspendingClock.Instant = .now) { lastHeard = now }

  /// Any answer shows that Emulatte is there, not only the confirmation.
  public mutating func heard(at now: SuspendingClock.Instant = .now) { lastHeard = now }

  public func isTooLong(at now: SuspendingClock.Instant = .now) -> Bool {
    now - lastHeard >= Self.limit
  }
}
