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
  /// The engine takes a window's connection at once.
  public static let engineAccepts = Duration.seconds(10)
  /// Longer than the manager's own wait, so that its reason arrives.
  public static let connection = Duration.seconds(20)
  /// Two requests to Android, which may take a minute each.
  public static let android = Duration.seconds(130)
  /// The window before has to end first, which takes 25 seconds at worst.
  public static let panel = Duration.seconds(45)

  /// What a closed window still had under way.
  public static let work = Duration.seconds(5)
  public static let leaseEnd = Duration.seconds(5)
  public static let panelCommand = Duration.seconds(5)

  /// Without a single byte leaving. Closing the engine's channel stops Android,
  /// so that one waits longer.
  public static let linkStall = Duration.seconds(10)
  public static let channelStall = Duration.seconds(60)

  /// The manager reads the launcher's files first.
  public static let handshake = Duration.seconds(30)
  public static let reportHandshake = Duration.seconds(10)
  public static let reportTransfer = Duration.seconds(10)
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
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit.interval) {
      [weak self] in self?.finish(.failure(.noReply(command: command)))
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
  fileprivate var interval: DispatchTimeInterval {
    let (seconds, attoseconds) = components
    return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
  }
}

/// Gives up waiting after the limit. The work may go on, so it must check for
/// itself whether it still may do anything.
func waits(atMost limit: Duration, for work: @escaping @Sendable () async -> Void) async {
  let pending = Pending<Void>().expire(after: limit, "")
  Task {
    await work()
    pending.finish(.success(()))
  }
  _ = try? await pending.value()
}
