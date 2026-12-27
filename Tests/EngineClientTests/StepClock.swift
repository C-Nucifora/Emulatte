import Synchronization

@testable import EngineClient

/// Time for `PanelClock` that passes in steps, and only while everybody waits. So a
/// test gives the same result however busy the machine is.
///
/// It can't show what real time does: a slow processor, a sleeping Mac, or work that
/// takes long without a pause. Say with `expect` how many tasks there are. If one of them
/// waits for anything but this clock, no time passes and the test ends at its suite's
/// limit. That cancels its task, which ends every pause.
final class StepClock: Sendable {
  private struct Sleeper {
    let wake: Int
    let continuation: CheckedContinuation<Void, any Error>
  }
  private struct State {
    var steps = 0
    var tasks = 1
    var stands = false
    var last = 0
    var sleepers: [Int: Sleeper] = [:]
    var cancelled: Set<Int> = []
  }
  private let state = Mutex(State())
  private let step: Duration
  private let onStep: @Sendable () -> Void

  /// Calls `onStep` for each step, before anybody goes on.
  init(step: Duration, onStep: @escaping @Sendable () -> Void = {}) {
    self.step = step
    self.onStep = onStep
  }

  var steps: Int { state.withLock { $0.steps } }
  var time: Duration { step * steps }
  func expect(_ tasks: Int) { state.withLock { $0.tasks = tasks } }
  /// No time passes any more. Only cancelling ends a pause.
  func stand() { state.withLock { $0.stands = true } }
  func taskEnded() {
    state.withLock { $0.tasks -= 1 }
    advance()
  }

  var clock: PanelClock { PanelClock(now: { self.time }, pause: { try await self.pause($0) }) }

  private func pause(_ duration: Duration) async throws {
    let id = state.withLock { state in
      state.last += 1
      return state.last
    }
    let count = max(1, Int((duration / step).rounded(.up)))
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in  // test-wait-ok Cancelling ends it, below.
        let isCancelled = state.withLock { state in
          if state.cancelled.remove(id) != nil { return true }
          state.sleepers[id] = Sleeper(wake: state.steps + count, continuation: continuation)
          return false
        }
        if isCancelled { continuation.resume(throwing: CancellationError()) } else { advance() }
      }
    } onCancel: {
      let sleeper = state.withLock { state in
        let sleeper = state.sleepers.removeValue(forKey: id)
        if sleeper == nil { state.cancelled.insert(id) }
        return sleeper
      }
      sleeper?.continuation.resume(throwing: CancellationError())
    }
  }

  private func advance() {
    while true {
      let passes = state.withLock { state in
        guard !state.stands, state.tasks > 0, state.sleepers.count == state.tasks else { return false }
        state.steps += 1
        return true
      }
      guard passes else { return }
      onStep()
      let due = state.withLock { state in
        let due = state.sleepers.filter { $0.value.wake <= state.steps }
        for id in due.keys { state.sleepers[id] = nil }
        return due.values.map(\.continuation)
      }
      for continuation in due { continuation.resume() }
      if !due.isEmpty { return }
    }
  }
}
