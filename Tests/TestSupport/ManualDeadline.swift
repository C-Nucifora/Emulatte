import Synchronization

/// One deadline. The peer fires it after seeing the request, even if it gets
/// there before the caller has finished arming the timer. Neither side waits.
package final class ManualDeadline: Sendable {
  private struct State {
    var limit: Duration?
    var action: (@Sendable () -> Void)?
    var fired = false
  }

  private let state = Mutex(State())

  package init() {}

  package var limit: Duration? { state.withLock { $0.limit } }

  package func schedule(_ limit: Duration, _ action: @escaping @Sendable () -> Void) {
    let due = state.withLock { state in
      state.limit = limit
      if !state.fired { state.action = action }
      return state.fired
    }
    if due { action() }
  }

  package func fire() {
    state.withLock {
      $0.fired = true
      return $0.action.take()
    }?()
  }
}
