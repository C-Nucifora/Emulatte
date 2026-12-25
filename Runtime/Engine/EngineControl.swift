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

  private let replies: ReplyQueue
  private let socket: LineSocket

  #if canImport(Darwin)
  /// The engine's identity, for checking who sent surfaces over Mach.
  package var peer: audit_token_t? { socket.peer }
  #endif

  /// Connects to the engine's control socket. Throws at once if the engine is
  /// not listening yet; see `EngineError.cannotConnect`.
  public init(socketPath: String) throws(EngineError) {
    let replies = ReplyQueue()
    self.replies = replies
    socket = try LineSocket(
      path: socketPath,
      onLine: { line throws(EngineError) in try replies.receive(line) },
      onEnd: { replies.end($0) })
  }

  deinit {
    socket.close()
  }

  /// Sends a command and waits for the engine's answer.
  ///
  /// Throws `EngineError`, or `CancellationError` if the task is cancelled.
  /// Cancelling stops the wait but does not recall a command already sent.
  public func perform(_ command: EngineCommand) async throws {
    _ = try await reply(to: command.encoded())
  }

  func reply(to line: String) async throws -> String {
    let wait = ReplyWait()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard wait.start(continuation) else { return }
        do {
          try replies.expect(line, { wait.finish($0.mapError { $0 }) }) { socket.send(line) }
        } catch {
          wait.finish(.failure(error))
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
        socket.send(line)
      }
    } catch {
      completion?(.failure(error))
    }
  }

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
    var waiting: [(command: String, completion: Completion)] = []
    var end: EngineError?
  }

  private let state = Mutex(State())

  /// Registers a command and sends it in one step, so both stay in order.
  func expect(
    _ command: String, _ completion: @escaping Completion, send: () -> Void
  ) throws(EngineError) {
    try state.withLock { state throws(EngineError) in
      if let end = state.end { throw end }
      state.waiting.append((command, completion))
      send()
    }
  }

  func receive(_ line: String) throws(EngineError) {
    let isError = line.hasPrefix("error ")
    let isSuccess = line == "ok" || line.hasPrefix("ok ")
    let next = state.withLock { state in
      (isSuccess || isError) && !state.waiting.isEmpty ? state.waiting.removeFirst() : nil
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
      defer { state.waiting = [] }
      return state.waiting
    }
    for entry in waiting { entry.completion(.failure(reason)) }
  }
}

/// Resumes a continuation once, with the answer or a cancellation, whichever
/// comes first.
private final class ReplyWait: Sendable {
  private enum State {
    case idle
    case waiting(CheckedContinuation<String, any Error>)
    case finished
  }

  private let state = Mutex(State.idle)

  /// False if the task was cancelled before it began to wait.
  func start(_ continuation: CheckedContinuation<String, any Error>) -> Bool {
    let started = state.withLock { state in
      guard case .idle = state else { return false }
      state = .waiting(continuation)
      return true
    }
    if !started { continuation.resume(throwing: CancellationError()) }
    return started
  }

  func finish(_ result: Result<String, any Error>) {
    let previous = state.withLock { state in
      defer { state = .finished }
      return state
    }
    if case .waiting(let continuation) = previous { continuation.resume(with: result) }
  }
}
