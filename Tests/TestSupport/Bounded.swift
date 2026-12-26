import Dispatch
import Synchronization

package struct Unfinished: Error {}

/// Fail a test even if the operation ignores cancellation. A task group would
/// wait for the losing task before returning. Keep blocking work off Swift's
/// cooperative pool so the test still has a thread on which to resume.
package func bounded<T: Sendable>(
  _ limit: DispatchTimeInterval = .seconds(45),
  _ work: @escaping @isolated(any) @Sendable () async throws -> T
) async throws -> T {
  // The suite can occupy the global queue with the very work we are timing.
  let queue = DispatchQueue(label: "EmulatteTests.deadline")
  let timer = DispatchSource.makeTimerSource(queue: queue)
  defer { timer.cancel() }
  return try await withCheckedThrowingContinuation { continuation in
    let pending = Mutex<CheckedContinuation<T, any Error>?>(continuation)
    @Sendable func end(_ result: Result<T, any Error>) {
      pending.withLock { $0.take() }?.resume(with: result)
    }
    let task = Task {
      do { end(.success(try await work())) }
      catch { end(.failure(error)) }
    }
    timer.setEventHandler {
      // A cancellation error can be the expected result. Fail before cancelling.
      end(.failure(Unfinished()))
      task.cancel()
    }
    timer.schedule(deadline: .now() + limit)
    timer.activate()
  }
}
