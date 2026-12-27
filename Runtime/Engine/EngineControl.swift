#if canImport(Darwin)
  import Darwin
#endif
import Synchronization

/// A connection that sends commands to a running engine.
///
/// ```swift
/// let control = try EngineControl(socketPath: path)
/// try await control.perform(.display(0, width: 1080, height: 2400))
/// control.post(.touch(display: 0, contacts: [TouchContact(id: 1, x: 0.5, y: 0.5)]))
/// ```
///
/// Commands reach the engine in the order of the calls, from any thread. The
/// engine finishes each one before it reads the next. It keeps keys and touches
/// down when a connection closes, so release them first.
public final class EngineControl: Sendable {
  public typealias Completion = @Sendable (Result<Void, EngineError>) -> Void

  /// How long `perform` waits for an answer. The engine answers at once, so this
  /// only ends the wait for one that hangs. The 30 s is a guess.
  public static let replyTimeout = Duration.seconds(30)

  private let replies: ReplyQueue
  private let socket: LineSocket

  #if canImport(Darwin)
  /// The engine's identity, for checking who sent surfaces over Mach.
  package var peer: audit_token_t? { socket.peer }
  #endif

  /// Connects to the engine's control socket. Throws at once if the engine is
  /// not listening yet; see `EngineError.cannotConnect`.
  public convenience init(socketPath: String) throws(EngineError) {
    self.init(try EngineConnection(socketPath: socketPath))
  }

  public convenience init(route: EngineRoute) throws(EngineError) {
    self.init(try route.open(.control))
  }

  public init(_ connection: EngineConnection) {
    let replies = ReplyQueue()
    self.replies = replies
    socket = LineSocket(
      connection: connection, keepLine: { replies.keepLine(bytes: $0) },
      onLine: { line throws(EngineError) in try replies.receive(line) },
      onEnd: { replies.end($0) })
  }

  deinit {
    socket.close()
  }

  /// Sends a command and waits for the engine's answer.
  ///
  /// Throws `EngineError`, or `CancellationError` if the task is cancelled.
  /// Cancelling stops the wait but does not recall a command already sent. Once
  /// `cancel()` returns, a command not sent yet never will be, so whatever the
  /// caller sends next is the engine's last word.
  public func perform(_ command: EngineCommand, timeout: Duration = replyTimeout) async throws {
    _ = try await reply(to: command.encoded(), timeout: timeout)
  }

  func reply(to line: String, timeout: Duration = replyTimeout) async throws -> String {
    let wait = ReplyWait()
    let deadline = Task {
      // Time the Mac spends asleep doesn't count.
      try await Task.sleep(for: timeout, clock: .suspending)
      wait.finish(.failure(EngineError.noReply(command: line)))
    }
    defer { deadline.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        wait.start(continuation) { () throws(EngineError) in
          try replies.expect(line, { wait.finish($0.mapError { $0 }) }) { socket.send(line, onSent: $0) }
        }
      }
    } onCancel: {
      wait.finish(.failure(CancellationError()))
    }
  }

  /// Sends a command without waiting, which keeps input events in order when
  /// they come from synchronous code. `completion` is called once with the
  /// engine's answer, on an arbitrary thread.
  public func post(_ command: EngineCommand, completion: Completion? = nil) {
    do throws(EngineError) {
      let line = try command.encoded()
      try replies.expect(line, { result in completion?(result.map { _ in () }) }) {
        socket.send(line, onSent: $0)
      }
    } catch {
      completion?(.failure(error))
    }
  }

  /// From now on `watch` hears when a command on this connection is overdue.
  public func report(to watch: AnswerWatch) { replies.report(to: watch) }

  /// Linux KEY_WAKEUP is idempotent. The power button would toggle the screen.
  public func wakeDisplay() {
    post(.key(code: 143, isDown: true))
    post(.key(code: 143, isDown: false))
  }

  /// Closes the connection. Commands still waiting fail with `.closed`. Safe
  /// to call more than once.
  public func close() {
    socket.close()
  }
}

/// Matches answers to commands. The engine answers in order, one line each.
final class ReplyQueue: Sendable {
  typealias Completion = @Sendable (Result<String, EngineError>) -> Void

  private struct State {
    var waiting: [(command: String, completion: Completion, time: Int)] = []
    var end: EngineError?
    var times = AnswerTimes()
  }

  private let state = Mutex(State())

  func report(to watch: AnswerWatch) { state.withLock { $0.times.report(to: watch) } }

  /// Registers a command and sends it in one step, so both stay in order. `send`
  /// gets what to call once the command has been written.
  func expect(
    _ command: String, _ completion: @escaping Completion,
    send: (@escaping @Sendable () -> Void) -> Void
  ) throws(EngineError) {
    try state.withLock { state throws(EngineError) in
      if let end = state.end { throw end }
      let time = state.times.add(.init(line: command))
      state.waiting.append((command, completion, time))
      send { self.state.withLock { $0.times.sent(time) } }
    }
  }

  // A single read can contain several answers and the start of another.
  // Only the command at the head of the queue owns the current line.
  func keepLine(bytes: Int) -> Bool {
    guard bytes > OutputLevel.replyBytes else { return true }
    let failed = state.withLock { state -> (Completion, EngineError)? in
      guard let first = state.waiting.first else { return nil }
      let output = first.command == OutputLevel.query
      guard output || bytes > LineSocket.lineBytes else { return nil }
      state.waiting.removeFirst()
      state.times.answered(first.time)
      return (first.completion, output ? .protocolViolation(line: "Reply too long") : .replyTooLarge)
    }
    guard let (complete, error) = failed else { return bytes <= LineSocket.lineBytes }
    complete(.failure(error))
    return false
  }

  func receive(_ line: String) throws(EngineError) {
    let isError = line.hasPrefix("error ")
    let isSuccess = line == "ok" || line.hasPrefix("ok ")
    let next = state.withLock { state -> (command: String, completion: Completion, time: Int)? in
      guard isSuccess || isError, !state.waiting.isEmpty else { return nil }
      let next = state.waiting.removeFirst()
      state.times.answered(next.time)
      return next
    }
    guard let next else { throw .protocolViolation(line: line) }
    next.completion(
      isError
        ? .failure(.rejected(command: next.command, reason: String(line.dropFirst("error ".count))))
        : .success(String(line.dropFirst("ok ".count))))
  }

  func end(_ reason: EngineError) {
    let waiting = state.withLock { state in
      state.end = reason
      state.times.end()
      defer { state.waiting = [] }
      return state.waiting
    }
    for entry in waiting { entry.completion(.failure(reason)) }
  }
}

/// Resumes a continuation once, with the answer, a cancellation or the deadline,
/// whichever comes first.
private final class ReplyWait: Sendable {
  private enum State {
    case idle
    case waiting(CheckedContinuation<String, any Error>)
    case finished(Result<String, any Error>)
  }

  private let state = Mutex(State.idle)

  /// Sends under the lock that `finish` takes. A cancellation then comes either
  /// before the command, which is never sent, or after it.
  func start(
    _ continuation: CheckedContinuation<String, any Error>, send: () throws(EngineError) -> Void
  ) {
    let early = state.withLock { state -> Result<String, any Error>? in
      if case .finished(let result) = state { return result }
      do throws(EngineError) {
        try send()
        state = .waiting(continuation)
        return nil
      } catch {
        state = .finished(.failure(error))
        return .failure(error)
      }
    }
    if let early { continuation.resume(with: early) }
  }

  func finish(_ result: Result<String, any Error>) {
    let previous = state.withLock { state in
      let previous = state
      if case .finished = state {} else { state = .finished(result) }
      return previous
    }
    if case .waiting(let continuation) = previous { continuation.resume(with: result) }
  }
}
