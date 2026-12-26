import Synchronization

/// Waits for a task that the code under test has to end. Awaiting one directly
/// ignores that this test was cancelled, so a broken feature would hang the run at
/// the suite's time limit instead of failing there.
///
/// Cancelling only helps if whatever `task` awaits co-operates. It can't interrupt
/// an await on another unstructured task, which never hears of it. `release` has to
/// end those, for example by opening what they wait for.
func outcome<Value: Sendable>(
  of task: Task<Value, any Error>, release: @escaping @Sendable () -> Void = {}
) async throws -> Value {
  try await withTaskCancellationHandler {
    try await task.value
  } onCancel: {
    task.cancel()
    release()
  }
}

func outcome(of task: Task<Void, Never>?) async {
  await withTaskCancellationHandler {
    await task?.value
  } onCancel: {
    task?.cancel()
  }
}

/// A delay that never passes by itself. Like a real one it ends when its task is
/// cancelled, and otherwise only with `wake`.
final class HeldDelay: Sendable {
  private let isOver = Mutex(false)
  func wake() { isOver.withLock { $0 = true } }
  func pass(_: Duration) async throws {
    while !isOver.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
  }
}
