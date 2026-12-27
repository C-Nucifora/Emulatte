import Dispatch
import Synchronization

/// Return the reply or cancel the work after `limit` awake. The main actor can receive
/// the answer even when all Swift workers are busy. Other callers may need a worker.
package func withDeadline<T: Sendable>(
  _ limit: Duration, throwing error: any Error & Sendable,
  isolation: isolated (any Actor)? = #isolation,
  _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
  try Task.checkCancellation()
  let answer = FirstAnswer<T>()
  let task = Task {
    do {
      try Task.checkCancellation()
      answer.give(.success(try await work()))
    } catch {
      answer.give(.failure(error))
    }
  }
  let deadline = QueueDeadline(after: limit) {
    answer.give(.failure(error)) { task.cancel() }
  }
  defer { deadline.cancel() }
  return try await withTaskCancellationHandler {
    try await answer.reply(isolation: isolation)
  } onCancel: {
    answer.give(.failure(CancellationError())) { task.cancel() }
  }
}

/// The first answer given, for one waiter.
package final class FirstAnswer<T: Sendable>: Sendable {
  private struct State {
    var claimed = false
    var waiting: CheckedContinuation<T, any Error>?
    var result: Result<T, any Error>?
  }

  private let state = Mutex(State())

  package init() {}

  /// Cancelling the task answers with `cancelled`.
  package func value(
    cancelled: T, isolation: isolated (any Actor)? = #isolation
  ) async -> T {
    let value = try? await withTaskCancellationHandler {
      try await reply(isolation: isolation)
    } onCancel: {
      give(.success(cancelled))
    }
    return value ?? cancelled
  }

  // A continuation can need a Swift worker before it hops back to the main actor.
  // Prefer the main queue for the wait only. Leave the work on its own executor.
  fileprivate func reply(isolation: isolated (any Actor)?) async throws -> T {
    guard isolation is MainActor else {
      return try await withCheckedThrowingContinuation { wait($0) }
    }
    return try await withTaskExecutorPreference(MainReplyExecutor.shared, isolation: isolation) {
      try await withCheckedThrowingContinuation { wait($0) }
    }
  }

  private func wait(_ continuation: CheckedContinuation<T, any Error>) {
    let result = state.withLock { state in
      if state.result == nil { state.waiting = continuation }
      return state.result
    }
    if let result { continuation.resume(with: result) }
  }

  /// Claim the answer before cancellation can produce its own error. Cancel outside
  /// the lock, but before the caller can start the next request on the same guest.
  package func give(_ result: Result<T, any Error>, beforeDelivery: () -> Void = {}) {
    let won = state.withLock { state in
      if state.claimed { return false }
      state.claimed = true
      return true
    }
    guard won else { return }
    beforeDelivery()
    let waiting = state.withLock { state -> CheckedContinuation<T, any Error>? in
      state.result = result
      defer { state.waiting = nil }
      return state.waiting
    }
    waiting?.resume(with: result)
  }
}

private final class MainReplyExecutor: TaskExecutor {
  static let shared = MainReplyExecutor()

  func enqueue(_ job: consuming ExecutorJob) {
    let pending = UnownedJob(job)
    DispatchQueue.main.async {
      pending.runSynchronously(
        isolatedTo: MainActor.shared.unownedExecutor, taskExecutor: self.asUnownedTaskExecutor())
    }
  }
}
