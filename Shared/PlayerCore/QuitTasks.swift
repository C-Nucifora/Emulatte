/// Work the app must finish before it can quit. A cancelled task stays
/// in the count until its operation has returned and released its resources.
@MainActor
package final class QuitTasks {
  package init() {}

  private var count = 0
  private var quitWait: CheckedContinuation<Void, Never>?
  package var busy: Bool { count > 0 }

  @discardableResult
  package func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    count += 1
    return Task {
      defer {
        count -= 1
        if !busy { quitWait.take()?.resume() }
      }
      await operation()
    }
  }

  /// One quit can be pending at a time. A stalled disk can cancel that quit,
  /// but the worker keeps its resources until it finishes.
  package func waitForQuit(within limit: Duration) async {
    guard busy, quitWait == nil else { return }
    let deadline = Task {
      do { try await Task.sleep(for: limit) } catch { return }
      if !Task.isCancelled { quitWait.take()?.resume() }
    }
    await withCheckedContinuation { quitWait = $0 }
    deadline.cancel()
  }
}
