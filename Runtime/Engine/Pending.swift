#if canImport(Darwin)
  import Dispatch
#else
  // Linux Dispatch does not mark every type as Sendable.
  @preconcurrency import Dispatch
#endif
import Synchronization

/// How long the parts of a private link wait for each other. A peer that stalls
/// must not keep a panel, a quit or a command waiting. Time asleep doesn't count.
/// `Docs/Design/Admission.md` lists what a person sees.
public enum LinkLimits {
  /// The engine answers each command in moments, also under load. While one takes
  /// longer than this it counts as not answering. `AnswerWatch` keeps the time.
  public static let engineAnswers = Duration.seconds(10)
  /// How much sooner than the launcher the manager gives up, so that its reason
  /// arrives. That covers a busy Mac on both sides of the link.
  public static let margin = Duration.seconds(2)

  /// The engine takes a window's connection at once.
  public static let engineAccepts = Duration.seconds(10)
  /// Longer than the manager's own wait, so that its reason arrives.
  public static let connection = Duration.seconds(20)
  /// Two requests to Android, which may take a minute each.
  public static let android = Duration.seconds(130)
  /// How long a window waits for a panel whose last window hasn't settled. That
  /// normally takes moments. The launcher waits longer, for the reason.
  public static let panelSettles = Duration.seconds(10)
  /// How often that starts again while the displays of other windows change, because
  /// the old panel has its place in their queue. `PanelChanges.queue` and a little more.
  public static let panelRounds = 7
  public static let panel = Duration.seconds(75)
  /// Asking Android what its image can do. A start doesn't wait longer for it, and
  /// a window's first connection asks again if there was no answer.
  public static let imageAnswers = Duration.seconds(5)

  /// Without a single byte leaving. Closing the engine's channel stops Android,
  /// so that one waits longer. A command that isn't written by then is overdue.
  public static let linkStall = Duration.seconds(10)
  public static let channelStall = Duration.seconds(60)

  /// The manager reads the launcher's files first.
  public static let handshake = Duration.seconds(30)
  public static let reportHandshake = Duration.seconds(10)
  public static let reportTransfer = Duration.seconds(10)
}

/// Runs something after a while. Only tests bring anything but `runLater`: a clock
/// that they move, to step through a deadline and see that nothing came early.
typealias Later = @Sendable (_ limit: Duration, _ action: @escaping @Sendable () -> Void) -> Void

/// Time asleep doesn't count.
let runLater: Later = { limit, action in
  DispatchQueue.global(qos: .userInitiated).asyncAfter(
    deadline: .now() + limit.interval, execute: action)
}

/// One answer that may come from another process, or never. The first outcome
/// counts. A connection that arrives after that is closed, because nobody has it.
public final class Pending<Value: Sendable>: Sendable {
  public typealias Outcome = Result<Value, EngineError>

  private struct State {
    var outcome: Outcome?
    var handlers: [@Sendable (Outcome) -> Void] = []
  }
  private let state = Mutex(State())

  public init() {}

  public func finish(_ outcome: Outcome) {
    let handlers = state.withLock { state -> [@Sendable (Outcome) -> Void] in
      guard state.outcome == nil else { return [] }
      state.outcome = outcome
      defer { state.handlers = [] }
      return state.handlers
    }
    for handler in handlers { handler(outcome) }
  }

  public func cancel() { finish(.failure(.closed)) }

  @discardableResult
  public func expire(after limit: Duration, _ command: String) -> Self {
    expire(after: limit, command, runLater)
  }

  @discardableResult
  func expire(after limit: Duration, _ command: String, _ later: Later) -> Self {
    later(limit) { [weak self] in
      self?.finish(.failure(.noReply(command: command)))
    }
    return self
  }

  /// Calls the handler once, at once if the outcome is known.
  public func whenFinished(_ handler: @escaping @Sendable (Outcome) -> Void) {
    let known = state.withLock { state -> Outcome? in
      if state.outcome == nil { state.handlers.append(handler) }
      return state.outcome
    }
    if let known { handler(known) }
  }

  /// Blocks this thread, so never call it on the main one. `cancel` ends it.
  public func wait() throws(EngineError) -> Value {
    let finished = DispatchSemaphore(value: 0)
    let result = Mutex<Outcome?>(nil)
    whenFinished { outcome in
      result.withLock { $0 = outcome }
      finished.signal()
    }
    finished.wait()
    guard let outcome = result.withLock({ $0 }) else { throw .closed }
    return try outcome.get()
  }

  /// Cancelling the task ends the wait at once.
  public func value() async throws -> Value {
    let outcome = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        whenFinished { continuation.resume(returning: $0) }
      }
    } onCancel: {
      cancel()
    }
    if case .failure = outcome { try Task.checkCancellation() }
    return try outcome.get()
  }
}

extension Duration {
  var interval: DispatchTimeInterval {
    let (seconds, attoseconds) = components
    return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
  }
}
