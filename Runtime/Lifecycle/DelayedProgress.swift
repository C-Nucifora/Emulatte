/// Shows progress only for work that takes noticeably long, and then long enough
/// to read it.
@MainActor
public enum DelayedProgress {
  /// Work that ends before this shows nothing.
  public static let delay = Duration.milliseconds(300)
  /// Whatever appeared stays at least this long.
  public static let minimum = Duration.seconds(1)

  public enum End: Sendable {
    /// The person closed the progress.
    case cancelled
    /// Something else was in the way when the progress was due, so nobody could
    /// have cancelled the work.
    case blocked
    /// The window has closed, and with it the way to cancel.
    case closed
  }

  /// Ends one piece of work, or several in a row, before they are done. The first
  /// reason stays. It also counts if the work has a result by then.
  @MainActor
  public final class Control {
    public private(set) var reason: End?
    fileprivate var onEnd: (() -> Void)?

    public init() {}

    public func end(_ reason: End) {
      guard self.reason == nil else { return }
      self.reason = reason
      onEnd?()
    }
  }

  /// How the delay passes. Only tests bring anything else, to hold it without a clock.
  @TaskLocal static var pause: @Sendable (Duration) async throws -> Void = {
    try await Task.sleep(for: $0)
  }

  /// Nil once `control` has a reason. What the work did doesn't matter then, not
  /// even a failure. It is cancelled, and nobody waits for it.
  ///
  /// `show` starts right after `canShow`, with nothing in between, and returns once
  /// the progress is on the screen, because the minimum starts there. `hide` is
  /// called after that, unless the person closed the progress.
  @discardableResult
  public static func run<Value: Sendable>(
    delay: Duration = delay, minimum: Duration = minimum, until control: Control = Control(),
    _ work: @escaping @Sendable () async throws -> Value,
    canShow: @escaping @MainActor () -> Bool = { true },
    show: @escaping @MainActor () async -> Void, hide: () async -> Void
  ) async throws -> Value? {
    guard control.reason == nil else { return nil }
    let state = State<Value>()
    let (news, sink) = AsyncStream.makeStream(of: Void.self)
    control.onEnd = { sink.finish() }
    defer { control.onEnd = nil }
    let working = Task {
      do { state.result = .success(try await work()) } catch { state.result = .failure(error) }
      sink.finish()
    }
    let presenting = Task {
      do {
        try await pause(delay)
        // The work can have ended while this got its turn.
        try Task.checkCancellation()
      } catch { return }
      guard control.reason == nil else { return }
      guard canShow() else { return control.end(.blocked) }
      state.hasBegun = true
      await show()
      state.shown = .now
    }
    for await _ in news {}
    if state.hasBegun {
      await presenting.value
      // Looks again and again, so that an end counts at once.
      while control.reason == nil, let shown = state.shown, .now < shown + minimum {
        do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
      }
      if control.reason != .cancelled { await hide() }
    } else {
      presenting.cancel()
      await presenting.value
    }
    // Only now, because all of that takes time, and a reason can come during it.
    guard control.reason == nil, let result = state.result else {
      working.cancel()
      return nil
    }
    return try result.get()
  }

  @MainActor private final class State<Value: Sendable> {
    var result: Result<Value, any Error>?
    var hasBegun = false
    var shown: SuspendingClock.Instant?
  }
}
