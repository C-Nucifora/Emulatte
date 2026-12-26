import Synchronization

/// A live subscription to a running engine, on its own connection.
///
/// ```swift
/// for try await event in try EngineEvents(socketPath: path) {
///     if case .frame(let display, _) = event { redraw(display) }
/// }
/// ```
///
/// The engine first repeats each requested layout, so a late subscriber misses
/// nothing. If the reader falls behind, a new frame replaces the unread one of
/// the same display. Every other event is kept. That includes surface frames,
/// because each one lends the reader a slot that only the reader can give back.
///
/// Iteration throws when the engine goes away and ends normally after
/// `close()`, or when the iterating task is cancelled. Cancelling closes the
/// subscription. Iterate from one task only.
public final class EngineEvents: AsyncSequence, Sendable {
  public typealias Element = EngineEvent
  public typealias Failure = EngineError

  private let mailbox: EventMailbox
  private let socket: LineSocket

  /// Connects and subscribes. Throws at once if the engine is not listening
  /// yet; see `EngineError.cannotConnect`.
  public convenience init(
    socketPath: String, frames: FrameSubscription = .all
  ) throws(EngineError) {
    try self.init(route: .socket(socketPath), frames: frames)
  }

  public convenience init(
    route: EngineRoute, frames: FrameSubscription = .all
  ) throws(EngineError) {
    // Checked before there is a connection that somebody would have to close.
    let command = try frames.encoded()
    self.init(try route.open(.control), command: command)
  }

  /// Takes over the connection, and closes it if this throws.
  public convenience init(
    _ connection: EngineConnection, frames: FrameSubscription = .all
  ) throws(EngineError) {
    let command: String
    do throws(EngineError) {
      command = try frames.encoded()
    } catch {
      connection.close()
      throw error
    }
    self.init(connection, command: command)
  }

  private init(_ connection: EngineConnection, command: String) {
    let mailbox = EventMailbox(command: command)
    self.mailbox = mailbox
    socket = LineSocket(
      connection: connection, keepLine: { mailbox.keepLine(bytes: $0) },
      onLine: { line throws(EngineError) in try mailbox.receive(line) },
      onEnd: { mailbox.end($0) })
    socket.send(command)
  }

  deinit {
    socket.close()
  }

  /// Ends the subscription and drops unread events. Safe to call more than once.
  public func close() {
    socket.close()
  }

  public func makeAsyncIterator() -> Iterator {
    Iterator(events: self)
  }

  public struct Iterator: AsyncIteratorProtocol {
    fileprivate let events: EngineEvents

    public mutating func next(
      isolation actor: isolated (any Actor)? = #isolation
    ) async throws(EngineError) -> EngineEvent? {
      let events = events
      if Task.isCancelled {
        events.close()
        return nil
      }
      return try await withTaskCancellationHandler {
        await withCheckedContinuation { events.mailbox.take($0) }
      } onCancel: {
        events.close()
      }.get()
    }
  }
}

/// Holds events between the socket and the reader.
final class EventMailbox: Sendable {
  typealias Reader = CheckedContinuation<Result<EngineEvent?, EngineError>, Never>

  private let command: String

  init(command: String) {
    self.command = command
  }

  private struct State {
    var isSubscribed = false
    var reportedSize = false
    var unread: [EngineEvent] = []
    var end: EngineError?
    var reader: Reader?
  }

  private let state = Mutex(State())

  func keepLine(bytes: Int) -> Bool {
    guard bytes > LineSocket.lineBytes else { return true }
    let report = state.withLock { state in
      // The first line belongs to the subscribe request, even when discarded.
      state.isSubscribed = true
      defer { state.reportedSize = true }
      return !state.reportedSize
    }
    if report { add(.replyTooLarge) }
    return false
  }

  func receive(_ line: String) throws(EngineError) {
    let isFirst = state.withLock { state in
      defer { state.isSubscribed = true }
      return !state.isSubscribed
    }
    if !isFirst { return add(try EngineEvent(line: line)) }
    if line == "ok" { return }
    if line.hasPrefix("error ") {
      throw .rejected(command: command, reason: String(line.dropFirst("error ".count)))
    }
    throw .protocolViolation(line: line)
  }

  func end(_ reason: EngineError) {
    let reader = state.withLock { state in
      state.end = reason
      if reason == .closed { state.unread = [] }
      defer { state.reader = nil }
      return state.reader
    }
    // A reader only waits while nothing is unread.
    reader?.resume(returning: Self.last(reason))
  }

  /// Answers with the next event, now or when it comes.
  func take(_ reader: Reader) {
    let answer: Result<EngineEvent?, EngineError>? = state.withLock { state in
      if !state.unread.isEmpty { return .success(state.unread.removeFirst()) }
      if let end = state.end { return Self.last(end) }
      precondition(state.reader == nil, "EngineEvents must be iterated from one task")
      state.reader = reader
      return nil
    }
    if let answer { reader.resume(returning: answer) }
  }

  private func add(_ event: EngineEvent) {
    let reader = state.withLock { state in
      if let reader = state.reader {
        state.reader = nil
        return Optional(reader)
      }
      if case .frame(let display, _) = event {
        state.unread.removeAll {
          if case .frame(display, _) = $0 { true } else { false }
        }
      }
      state.unread.append(event)
      return nil
    }
    reader?.resume(returning: .success(event))
  }

  private static func last(_ end: EngineError) -> Result<EngineEvent?, EngineError> {
    end == .closed ? .success(nil) : .failure(end)
  }
}
