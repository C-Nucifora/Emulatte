#if canImport(Darwin)
  import Dispatch
#else
  // Linux Dispatch does not mark every type as Sendable.
  @preconcurrency import Dispatch
#endif
import Synchronization

/// Says whether the engine answers. Each command has a time of its own, from when
/// the engine could begin it until its answer. The engine counts as stalled exactly
/// while one of them is older than `limit`. Work on this side is never part of it.
public final class AnswerWatch: Sendable {
  private struct State {
    var last = 0
    /// Every command without an answer, and whether it is overdue.
    var waiting: [Int: Bool] = [:]
    var isStalled: Bool { waiting.values.contains(true) }
  }
  private let state = Mutex(State())
  private let limit: Duration
  private let onChange: @Sendable (Bool) -> Void

  /// `onChange` hears each change once, in order, on any thread. It must return at
  /// once and not ask this again.
  public init(
    limit: Duration = LinkLimits.engineAnswers,
    onChange: @escaping @Sendable (Bool) -> Void = { _ in }
  ) {
    self.limit = limit
    self.onChange = onChange
  }

  public var isStalled: Bool { state.withLock { $0.isStalled } }

  func began() -> Int {
    let id = state.withLock { state in
      state.last += 1
      state.waiting[state.last] = false
      return state.last
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit.interval) {
      [weak self] in
      self?.change { state in if state.waiting[id] != nil { state.waiting[id] = true } }
    }
    return id
  }

  /// Any answer counts, also a refusal or the end of the connection.
  func ended(_ id: Int) { change { $0.waiting[id] = nil } }

  // Calls out under the lock, or two changes could arrive in the wrong order.
  private func change(_ body: (inout State) -> Void) {
    state.withLock { state in
      let before = state.isStalled
      body(&state)
      if state.isStalled != before { onChange(state.isStalled) }
    }
  }
}
