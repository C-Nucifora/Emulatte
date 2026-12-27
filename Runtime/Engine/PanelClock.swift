/// How time passes for everything that waits for panels. Tests bring their own.
///
/// Time asleep doesn't count, or whoever waited when the Mac went to sleep would give
/// up as it wakes.
public struct PanelClock: Sendable {
  package let now: @Sendable () -> Duration
  package let pause: @Sendable (Duration) async throws -> Void

  package init(
    now: @escaping @Sendable () -> Duration,
    pause: @escaping @Sendable (Duration) async throws -> Void
  ) {
    self.now = now
    self.pause = pause
  }

  public static let awake: PanelClock = {
    let start = SuspendingClock.now
    return PanelClock(
      now: { SuspendingClock.now - start },
      pause: { try await Task.sleep(for: $0, clock: .suspending) })
  }()
}
