import Foundation

/// Give Android time to finish an update before confirming a missing launcher.
/// Neither a paused guest nor a sleeping Mac can finish the update.
@MainActor
public final class LauncherRecheck {
  private let session: UUID
  private let missing: LauncherLedger.IDs
  private var remaining: Duration = .seconds(15)
  private var timer: (id: UUID, deadline: SuspendingClock.Instant, task: Task<Void, Never>)?
  public private(set) var confirming = false

  public init(session: UUID, missing: LauncherLedger.IDs) {
    self.session = session
    self.missing = missing
  }

  /// The second list arrived, but a pause made it stale before removal finished.
  /// The safety delay has elapsed. Ask again only about apps missing from both lists.
  public static func interruptRemoval(
    _ task: Task<Void, Never>, session: UUID, missing: LauncherLedger.IDs
  ) -> LauncherRecheck {
    task.cancel()
    let check = LauncherRecheck(session: session, missing: missing)
    check.remaining = .zero
    return check
  }

  deinit { timer?.task.cancel() }

  /// The caller cancels a confirmation already in flight before pausing it.
  public func pause(at now: SuspendingClock.Instant = .now) {
    if let timer {
      timer.task.cancel()
      remaining = max(.zero, now.duration(to: timer.deadline))
      self.timer = nil
    }
    confirming = false
  }

  /// The session can pause or change while the wakeup is queued.
  @discardableResult
  public func resume(
    runningSession: @escaping @MainActor () -> UUID?,
    now: SuspendingClock.Instant = .now,
    sleep: @escaping @MainActor (SuspendingClock.Instant) async throws -> Void = {
      try await Task.sleep(until: $0, clock: .suspending)
    },
    confirm: @escaping @MainActor (LauncherLedger.IDs) -> Void
  ) -> Task<Void, Never>? {
    guard timer == nil, !confirming, runningSession() == session else { return nil }
    let deadline = now + remaining
    let id = UUID()
    let task = Task { [weak self] in
      defer {
        // A pause and resume may have already installed another timer.
        if self?.timer?.id == id { self?.timer = nil }
      }
      do { try await sleep(deadline) } catch { return }
      guard !Task.isCancelled, let self else { return }
      remaining = .zero
      guard runningSession() == session else { return }
      confirming = true
      confirm(missing)
    }
    timer = (id, deadline, task)
    return task
  }
}
