/// Waits for a task that the code under test has to end. Awaiting one directly
/// ignores that this test was cancelled, so a broken feature would hang the run at
/// the suite's time limit instead of failing there.
func outcome<Value: Sendable>(of task: Task<Value, any Error>) async throws -> Value {
  try await withTaskCancellationHandler {
    try await task.value
  } onCancel: {
    task.cancel()
  }
}

func outcome(of task: Task<Void, Never>?) async {
  await withTaskCancellationHandler {
    await task?.value
  } onCancel: {
    task?.cancel()
  }
}
