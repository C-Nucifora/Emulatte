/// Shows progress only for work that takes noticeably long, and then long enough
/// to read it.
@MainActor
public enum DelayedProgress {
  /// Work that ends before this shows nothing.
  public static let delay = Duration.milliseconds(300)
  /// Whatever appeared stays at least this long.
  public static let minimum = Duration.seconds(1)

  /// Nil if the person closed the progress, which `isDismissed` tells. What the work
  /// did doesn't matter then, not even a failure.
  ///
  /// If `canShow` is false when the progress is due, something else is in the way.
  /// Nobody could cancel the work then, so `blocked` has to end it, for example with
  /// an error. Nothing appears. `show` returns once the progress is on the screen,
  /// because the minimum starts there. `hide` is called only after that.
  @discardableResult
  public static func run<Value: Sendable>(
    delay: Duration = delay, minimum: Duration = minimum,
    _ work: () async throws -> Value, canShow: @escaping @MainActor () -> Bool = { true },
    blocked: @escaping @MainActor () -> Void = {},
    show: @escaping @MainActor () async -> Void,
    isDismissed: () -> Bool = { false }, hide: () async -> Void
  ) async throws -> Value? {
    let state = State()
    let presenting = Task {
      do {
        try await Task.sleep(for: delay)
        // The work can have ended while this got its turn.
        try Task.checkCancellation()
      } catch { return }
      guard canShow() else { return blocked() }
      state.hasBegun = true
      await show()
      state.shown = .now
    }
    let result: Result<Value, any Error>
    do { result = .success(try await work()) } catch { result = .failure(error) }
    if state.hasBegun {
      await presenting.value
      // Looks again and again, so that closing it ends this at once.
      while !isDismissed(), let shown = state.shown, .now < shown + minimum {
        do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
      }
      if !isDismissed() { await hide() }
    } else {
      presenting.cancel()
    }
    return isDismissed() ? nil : try result.get()
  }

  @MainActor private final class State {
    var hasBegun = false
    var shown: SuspendingClock.Instant?
  }
}
