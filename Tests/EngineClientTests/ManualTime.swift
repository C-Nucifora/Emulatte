import Dispatch
import Synchronization

@testable import EngineClient

/// Time that passes only when a test says so, however busy the machine is.
final class ManualTime: Sendable {
  private struct State {
    var now = Duration.zero
    var timers: [(limit: Duration, due: Duration, action: @Sendable () -> Void)] = []
    var started: [Duration] = []
  }
  private let state = Mutex(State())

  var later: Later {
    { limit, action in
      self.state.withLock { state in
        state.timers.append((limit, state.now + limit, action))
        state.started.append(limit)
      }
    }
  }

  /// Runs what is due by then before it returns.
  func pass(_ time: Duration) {
    let due = state.withLock { state in
      state.now += time
      let due = state.timers.filter { $0.due <= state.now }
      state.timers.removeAll { $0.due <= state.now }
      return due.sorted { $0.due < $1.due }
    }
    for timer in due { timer.action() }
  }

  /// Returns once this many timers with this limit have started, also earlier ones.
  func started(_ count: Int, of limit: Duration) async throws {
    while state.withLock({ $0.started.count { $0 == limit } }) < count {
      try await Task.sleep(for: .milliseconds(1))
    }
  }
}

/// Runs something that blocks on a thread of its own. Swift has few threads for
/// tasks, sometimes one, and whatever ends the wait may need it.
func blocking<Value: Sendable>(
  _ work: @escaping @Sendable () throws -> Value
) async throws -> Value {
  try await withCheckedThrowingContinuation { continuation in
    DispatchQueue.global().async { continuation.resume(with: Result { try work() }) }
  }
}
