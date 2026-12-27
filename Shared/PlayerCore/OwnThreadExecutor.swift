import Foundation

/// Runs each job of a task on a thread of its own, for work that blocks: waiting for one of the
/// engine's commands, which can take seconds or longer. On Swift's threads, of which there is one
/// for each processor, such a wait holds up every other task. The task stays the same task, so
/// cancelling it works as before. The number of threads isn't limited. It follows the number of
/// these waits under way.
public final class OwnThreadExecutor: TaskExecutor {
  public static let shared = OwnThreadExecutor()

  public func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    let thread = Thread { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    thread.name = "blocking work"
    thread.qualityOfService = .userInitiated
    thread.start()
  }
}

/// Runs blocking work for an async caller on a thread of its own, within the caller's task.
package func onOwnThread<Value: Sendable>(
  _ work: @escaping @Sendable () throws -> Value
) async throws -> Value {
  try await withTaskExecutorPreference(OwnThreadExecutor.shared) { try work() }
}
