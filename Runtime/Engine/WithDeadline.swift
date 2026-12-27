import Synchronization

/// `work`, or `error` once `limit` awake has passed, with the work cancelled. The time is counted
/// by a `QueueDeadline`, so busy Swift threads can't delay it. It resumes a caller on an actor with
/// a thread of its own, such as the main actor, without needing one of Swift's. Other callers still
/// need one to hear the answer. It returns at the limit without waiting for cancelled work to end.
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
    try await withCheckedThrowingContinuation { answer.wait($0) }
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

  /// Waits on the caller's actor. An `AsyncStream` would need one of Swift's threads to wake even
  /// a caller on the main actor. Cancelling the task answers with `cancelled`.
  package func value(
    cancelled: T, isolation: isolated (any Actor)? = #isolation
  ) async -> T {
    let value = try? await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { wait($0) }
    } onCancel: {
      give(.success(cancelled))
    }
    return value ?? cancelled
  }

  func wait(_ continuation: CheckedContinuation<T, any Error>) {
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
