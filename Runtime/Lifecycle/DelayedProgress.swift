/// Shows progress only for work that takes noticeably long, and then long enough
/// to read it.
@MainActor
public enum DelayedProgress {
  /// Work that ends before this shows nothing.
  public static let delay = Duration.milliseconds(300)
  /// Whatever appeared stays at least this long.
  public static let minimum = Duration.seconds(1)

  /// `hide` is called only after `show`, and not if the person closed the progress
  /// themselves, which `isDismissed` tells.
  public static func run<Value: Sendable>(
    delay: Duration = delay, minimum: Duration = minimum,
    _ work: () async throws -> Value, show: @escaping @MainActor () -> Void,
    isDismissed: () -> Bool = { false }, hide: () async -> Void
  ) async throws -> Value {
    let shown = Shown()
    let timer = Task {
      do { try await Task.sleep(for: delay) } catch { return }
      shown.time = .now
      show()
    }
    let result: Result<Value, any Error>
    do { result = .success(try await work()) } catch { result = .failure(error) }
    timer.cancel()
    if let time = shown.time, !isDismissed() {
      // Looks again and again, so that closing it ends this at once.
      while !isDismissed(), .now < time + minimum {
        do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
      }
      if !isDismissed() { await hide() }
    }
    return try result.get()
  }

  @MainActor private final class Shown {
    var time: SuspendingClock.Instant?
  }
}
