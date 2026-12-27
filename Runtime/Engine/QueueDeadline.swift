import Dispatch
import Foundation
import Synchronization

/// Runs an action once, after a time awake, on a queue of its own. A deadline that a Swift task
/// sleeps for fires late while Swift's threads are busy, which is when a person needs it most. The
/// action runs on the queue that all these share, so it must be quick.
package final class QueueDeadline: Sendable {
  private static let queue = DispatchQueue(label: "Emulatte.deadlines", qos: .userInitiated)
  private let action: Mutex<(@Sendable () -> Void)?>

  /// Tests can advance time at a particular request without changing other tasks' clocks.
  @TaskLocal package static var schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = {
    limit, fire in
    let (seconds, attoseconds) = limit.components
    let delay = Double(seconds) + Double(attoseconds) / 1e18
    QueueDeadline.queue.asyncAfter(deadline: .now() + delay, execute: fire)
  }

  /// The deadline stays armed until it fires or is cancelled, whether or not anyone keeps it.
  package init(after limit: Duration, _ action: @escaping @Sendable () -> Void) {
    self.action = Mutex(action)
    Self.schedule(limit) {
      self.action.withLock { $0.take() }?()
    }
  }

  package func cancel() {
    action.withLock { $0 = nil }
  }
}
