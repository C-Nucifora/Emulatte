import EngineClient

/// Spaces out the Mac's positions, keeping the newest one that has to wait.
struct LocationThrottle: Sendable {
  /// Android's GPS asks about once a second and the engine only keeps the newest
  /// position, so sending more often changes nothing. The engine also carries a
  /// moving position forward for up to a second, which covers the gap.
  static let interval = Duration.seconds(1)

  enum Decision: Equatable {
    case send
    /// Held. Call `flush` after this long.
    case wait(Duration)
    /// Held for a `flush` that is already due.
    case held
  }

  private var lastSent: ContinuousClock.Instant?
  private var pending: LocationFix?

  mutating func offer(_ fix: LocationFix, at now: ContinuousClock.Instant) -> Decision {
    if pending != nil {
      pending = fix
      return .held
    }
    if let lastSent {
      let elapsed = lastSent.duration(to: now)
      if elapsed < Self.interval {
        pending = fix
        return .wait(Self.interval - elapsed)
      }
    }
    lastSent = now
    return .send
  }

  mutating func flush(at now: ContinuousClock.Instant) -> LocationFix? {
    guard let fix = pending else { return nil }
    pending = nil
    lastSent = now
    return fix
  }
}
