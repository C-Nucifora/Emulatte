import Synchronization

@testable import EngineClient

/// Time that passes only when a test says so, however busy the machine is. Let all
/// but `tick` of a limit pass to see that nothing came early.
final class ManualTime: Sendable {
  private struct State {
    var now = Duration.zero
    var timers: [(limit: Duration, due: Duration, action: @Sendable () -> Void)] = []
    var started: [Duration] = []
  }
  private let state = Mutex(State())
  static let tick = Duration.nanoseconds(1)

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

  /// The limits of all timers so far.
  var limits: [Duration] { state.withLock { $0.started } }

  /// Returns once this many timers with this limit have started, also earlier ones.
  func started(_ count: Int, of limit: Duration) async throws {
    while state.withLock({ $0.started.count { $0 == limit } }) < count {
      try await Task.sleep(for: .milliseconds(1))
    }
  }
}
