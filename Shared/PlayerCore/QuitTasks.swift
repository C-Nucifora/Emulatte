import EngineClient
import Foundation

/// Work the app must finish before it can quit. A cancelled task stays
/// in the count until its operation has returned and released its resources.
package final class QuitTasks: Sendable {
  /// The manager and its detached engine commands share one count. A probe
  /// can return an error before the operating system reports its exit.
  package static let instances = QuitTasks()

  package init() {}

  private let pending = DispatchGroup()
  package var busy: Bool { pending.wait(timeout: .now()) == .timedOut }

  @MainActor @discardableResult
  package func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    pending.enter()
    return Task {
      defer { pending.leave() }
      await operation()
    }
  }

  /// Register before launch. Only a failed launch or the child's actual exit
  /// can release this hold, even if the caller has already stopped waiting.
  func launch(_ process: Process) throws -> DispatchSemaphore {
    let exited = DispatchSemaphore(value: 0)
    pending.enter()
    process.terminationHandler = { [pending] _ in
      pending.leave()
      exited.signal()
    }
    do {
      try launchProcess(process)
      return exited
    } catch {
      pending.leave()
      throw error
    }
  }

  /// A stalled disk can cancel this quit. A new attempt gets its own deadline
  /// and the original worker keeps its resources until it finishes.
  @MainActor
  package func waitForQuit(within limit: Duration) async {
    guard busy else { return }
    let done = FirstAnswer<Void>()
    let deadline = QueueDeadline(after: limit) { done.give(.success(())) }
    defer { deadline.cancel() }
    pending.notify(queue: .main) { [weak done] in done?.give(.success(())) }
    await done.value(cancelled: ())
  }
}
