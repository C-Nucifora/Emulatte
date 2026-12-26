import Dispatch
import Synchronization

package struct Unfinished: Error {}

private struct Wait<T: Sendable> {
  var caller: CheckedContinuation<T, any Error>?
  var work: Task<Void, Never>?
  var abandoned = false
}

/// Fail a test even if the operation ignores cancellation. A task group would
/// wait for the losing task before returning. Keep blocking work off Swift's
/// cooperative pool so the test still has a thread on which to resume.
///
/// The limit counts from when `work` gets its turn on its actor, so time spent
/// queued behind other tests isn't charged to it. Cancelling the caller, as a
/// test's time limit does, ends the wait at once. Pass `throughCancellation`
/// for work that has to finish then.
///
/// It cannot stop work that ignores cancellation, which stays suspended. It
/// cannot report anything if every Swift worker is blocked, or if the caller's
/// own actor is. Work whose actor never frees up has no limit of its own, so
/// only the caller's cancellation ends that wait. Give the suite a time limit.
package func bounded<T: Sendable>(
  _ limit: DispatchTimeInterval = .seconds(45), throughCancellation: Bool = false,
  _ work: @escaping @isolated(any) @Sendable () async throws -> T
) async throws -> T {
  // The suite can occupy the global queue with the very work we are timing.
  let queue = DispatchQueue(label: "EmulatteTests.deadline")
  let wait = Mutex(Wait<T>())
  @Sendable func end(_ result: Result<T, any Error>) {
    wait.withLock { $0.caller.take() }?.resume(with: result)
  }
  // Fail before cancelling. A cancellation error can be the expected result.
  @Sendable func abandon() {
    let task = wait.withLock { state in
      state.abandoned = true
      return state.work
    }
    end(.failure(Unfinished()))
    task?.cancel()
  }
  @Sendable func run(on actor: isolated (any Actor)?) async {
    queue.asyncAfter(deadline: .now() + limit) { abandon() }
    do { end(.success(try await work())) }
    catch { end(.failure(error)) }
  }
  return try await withTaskCancellationHandler {
    try await withCheckedThrowingContinuation { continuation in
      let abandoned = wait.withLock { state in
        if !state.abandoned { state.caller = continuation }
        return state.abandoned
      }
      if abandoned { return continuation.resume(throwing: Unfinished()) }
      let task = Task { await run(on: work.isolation) }
      let late = wait.withLock { state in
        state.work = task
        return state.abandoned
      }
      if late { task.cancel() }
    }
  } onCancel: {
    if !throughCancellation { abandon() }
  }
}
