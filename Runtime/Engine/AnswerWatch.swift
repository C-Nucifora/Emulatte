import Synchronization

/// Says whether the engine answers. It counts as stalled exactly while a command
/// that it could work on is older than `limit`. `AnswerTimes` says when that is.
public final class AnswerWatch: Sendable {
  /// What a person can notice when it takes too long.
  public enum Operation: Sendable {
    case pause, resume, microphone, other

    /// From a command as the engine reads it.
    init(line: String) {
      switch line {
      case "pause": self = .pause
      case "resume": self = .resume
      case "microphone on", "microphone off": self = .microphone
      default: self = .other
      }
    }

    public var overdueText: String {
      switch self {
      case .pause:
        "Android hasn’t finished pausing. Wait a moment. If it still doesn’t respond, restart Android."
      case .resume:
        "Android hasn’t resumed. Wait a moment. If it still doesn’t respond, restart Android."
      case .microphone:
        "Android hasn’t confirmed the microphone change. If it still doesn’t respond, restart Android."
      case .other: LinkRefusal.stalledText
      }
    }
  }

  private struct State {
    var last = 0
    /// What has no answer yet, by the order in which it began.
    var waiting: [Int: (operation: Operation, isOverdue: Bool)] = [:]
    var oldestOverdue: Operation? {
      waiting.filter(\.value.isOverdue).min { $0.key < $1.key }?.value.operation
    }
  }
  private let state = Mutex(State())
  private let limit: Duration
  private let writingLimit: Duration
  private let later: Later
  private let onChange: @Sendable (Operation?) -> Void

  /// `onChange` hears the oldest overdue operation whenever that changes, and nil
  /// once there is none. The calls come in order, on any thread. It must return at
  /// once and not ask this again.
  ///
  /// `writingLimit` is for a command that this Mac hasn't written yet. That is not
  /// the engine's time, but if it never ends, nothing reaches Android either.
  public convenience init(
    limit: Duration = LinkLimits.engineAnswers, writingLimit: Duration = LinkLimits.channelStall,
    onChange: @escaping @Sendable (Operation?) -> Void = { _ in }
  ) {
    self.init(limit: limit, writingLimit: writingLimit, later: runLater, onChange: onChange)
  }

  init(
    limit: Duration = LinkLimits.engineAnswers, writingLimit: Duration = LinkLimits.channelStall,
    later: @escaping Later, onChange: @escaping @Sendable (Operation?) -> Void = { _ in }
  ) {
    self.later = later
    self.limit = limit
    self.writingLimit = writingLimit
    self.onChange = onChange
  }

  public var isStalled: Bool { state.withLock { $0.oldestOverdue != nil } }

  fileprivate func began(_ operation: Operation, isSent: Bool) -> Int {
    let id = state.withLock { state in
      state.last += 1
      state.waiting[state.last] = (operation, false)
      return state.last
    }
    later(isSent ? limit : writingLimit) { [weak self] in
      self?.change { $0.waiting[id]?.isOverdue = true }
    }
    return id
  }

  fileprivate func ended(_ id: Int) { change { $0.waiting[id] = nil } }

  // Calls out under the lock, or two changes could arrive in the wrong order.
  private func change(_ body: (inout State) -> Void) {
    state.withLock { state in
      let before = state.oldestOverdue
      body(&state)
      let now = state.oldestOverdue
      if now != before { onChange(now) }
    }
  }
}

/// The commands on one connection to the engine that have no answer yet. It belongs
/// to the state of the connection, under the same lock.
///
/// The engine finishes each before it reads the next, on the control connection
/// and on the channel. So only the first one can be late. Its time starts when it
/// has been written and everything before it has an answer.
struct AnswerTimes {
  private struct Command {
    let id: Int
    let operation: AnswerWatch.Operation
  }
  private var last = 0
  /// Commands are written in order.
  private var lastSent = 0
  private var waiting: [Command] = []
  private var watch: AnswerWatch?
  private var timed: (id: Int, isSent: Bool, time: Int)?

  mutating func report(to watch: AnswerWatch) {
    stop()
    self.watch = watch
    timeFirst()
  }

  /// Call this in the order in which the commands go out.
  mutating func add(_ operation: AnswerWatch.Operation) -> Int {
    last += 1
    waiting.append(Command(id: last, operation: operation))
    timeFirst()
    return last
  }

  /// The answer can come before the writer says this.
  mutating func sent(_ id: Int) {
    lastSent = max(lastSent, id)
    timeFirst()
  }

  /// Any answer counts, also a refusal.
  mutating func answered(_ id: Int) {
    if let index = waiting.firstIndex(where: { $0.id == id }) { waiting.remove(at: index) }
    timeFirst()
  }

  /// The connection has ended, so nothing is owed any more.
  mutating func end() {
    waiting = []
    timeFirst()
  }

  private mutating func stop() {
    if let timed { watch?.ended(timed.time) }
    timed = nil
  }

  private mutating func timeFirst() {
    guard let watch else { return }
    let first = waiting.first
    let isSent = first.map { $0.id <= lastSent } ?? false
    if let timed, timed.id == first?.id, timed.isSent == isSent { return }
    stop()
    if let first {
      timed = (first.id, isSent, watch.began(first.operation, isSent: isSent))
    }
  }
}
