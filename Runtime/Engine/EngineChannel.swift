import Synchronization

/// One use of a display by one window. The number tells it from the windows that
/// had the display before, so a late request can't reach the next one.
public struct WindowLease: Hashable, Sendable {
  public let display: Int
  public let number: UInt32

  /// Nil unless the display is one that windows use and the number is not 0.
  public init?(display: Int, number: UInt32) {
    guard 1...15 ~= display, number > 0 else { return nil }
    self.display = display
    self.number = number
  }
}

/// What a connection may do. The engine keeps this with the connection, and
/// whoever holds the other end can't change it.
public enum ConnectionRole: Hashable, Sendable {
  case manager
  case window(WindowLease)
}

public enum ConnectionKind: UInt8, Sendable {
  case control = 1
  case guest = 2
}

/// The private channel on which the manager passes connections to its engine.
///
/// The engine has no named sockets, so nobody can connect to it without this.
/// The channel is the engine's standard input. When it closes, the engine shuts
/// Android down. `Docs/Design/Admission.md` has the format.
public final class EngineChannel: Sendable {
  public typealias Completion = @Sendable (Result<Void, EngineError>) -> Void

  /// How many connections the engine may owe an answer for. It normally answers at
  /// once. Each holds an open file here, so this bounds what a stalled engine can
  /// make the manager hold. Windows get fewer, so that the manager always has room
  /// for its own. Ending a lease always works.
  public static let outstandingLimit = 128
  public static let outstandingWindowLimit = 96

  /// Who a connection is for, whatever the engine lets it do. An older image gives
  /// a window the manager's role, and the manager looks things up for launchers.
  public enum Requester: Sendable { case manager, window }

  private struct Request {
    let requester: Requester
    /// Our copy of the engine's end. Something must own it while it is in flight.
    let passed: OwnedDescriptor?
    let completion: Completion
    let time: Int
  }

  private final class Requests: Sendable {
    struct State {
      var lastID: UInt64 = 0
      var waiting: [UInt64: Request] = [:]
      var times = AnswerTimes()
    }
    let state = Mutex(State())

    func answer(_ record: RecordSocket.Record) throws(EngineError) {
      let bytes = record.bytes
      let request = state.withLock { state in
        let request =
          bytes[0] == EngineChannel.version
          ? state.waiting.removeValue(forKey: bytes.recordID) : nil
        if let request { state.times.answered(request.time) }
        return request
      }
      guard let request else {
        throw .protocolViolation(line: bytes.map(String.init).joined(separator: " "))
      }
      request.completion(
        bytes[1] == 0 ? .success(()) : .failure(.connectionRefused(result: bytes[1])))
    }

    func end(_ reason: EngineError) {
      let waiting = state.withLock { state in
        state.times.end()
        defer { state.waiting = [:] }
        return state.waiting
      }
      for request in waiting.values { request.completion(.failure(reason)) }
    }
  }

  private let requests = Requests()
  private let socket: RecordSocket

  /// Makes the channel. Give `engineEnd` to the engine as its standard input,
  /// then drop it. While a copy is open here, the engine's exit goes unnoticed.
  public static func make() throws(EngineError) -> (
    channel: EngineChannel, engineEnd: OwnedDescriptor
  ) {
    let (own, engineEnd) = try OwnedDescriptor.socketPair()
    return (EngineChannel(own), engineEnd)
  }

  private init(_ descriptor: OwnedDescriptor) {
    socket = RecordSocket(
      descriptor, stallLimit: LinkLimits.channelStall,
      onRecord: { [requests] _, record throws(EngineError) in try requests.answer(record) },
      onEnd: { [requests] in requests.end($0) })
  }

  deinit { socket.close() }

  /// From now on `watch` hears when a record is overdue. Call this once the engine
  /// has answered, because it sets up Android's devices first.
  public func report(to watch: AnswerWatch) {
    requests.state.withLock { $0.times.report(to: watch) }
  }

  /// Makes a connection and passes its other end to the engine. The caller owns
  /// the descriptor that this returns.
  ///
  /// This doesn't wait. What is written before the engine accepts is read later.
  /// If the engine refuses, the connection ends. `completion` is called once, on
  /// an arbitrary thread. The first answer comes only after the engine has set up
  /// Android's devices, so there is no time limit.
  public func open(
    _ kind: ConnectionKind, as role: ConnectionRole, for requester: Requester = .manager,
    completion: @escaping Completion = { _ in }
  ) throws(EngineError) -> OwnedDescriptor {
    let (own, passed) = try OwnedDescriptor.socketPair()
    try send(kind: kind.rawValue, role: role, for: requester, passing: passed, completion)
    return own
  }

  /// A connection that the engine has accepted, for a window. Whoever waits can
  /// give up. The record still counts until the engine answers it, because its
  /// descriptor needs an owner that long.
  public func accepted(
    _ kind: ConnectionKind, as role: ConnectionRole, within limit: Duration = LinkLimits.engineAccepts
  ) -> Pending<OwnedDescriptor> {
    let pending = Pending<OwnedDescriptor>()
    // Our end closes as soon as nobody waits for it.
    let holder = Holder()
    do throws(EngineError) {
      let (own, passed) = try OwnedDescriptor.socketPair()
      holder.keep(own)
      pending.whenFinished { _ in holder.drop() }
      try send(kind: kind.rawValue, role: role, for: .window, passing: passed) { result in
        guard let own = holder.take() else { return }
        pending.finish(result.map { own })
      }
    } catch {
      pending.finish(.failure(error))
    }
    return pending.expire(after: limit, "connection")
  }

  /// Ends every connection of this lease and of earlier ones of its display.
  /// Returns once the engine says that they have all ended, or has gone itself.
  /// There is no time limit, because the panel can't change hands before that.
  public func end(_ lease: WindowLease) async throws {
    let pending = Pending<Void>()
    do throws(EngineError) {
      try send(kind: Self.endKind, role: .window(lease), for: .manager, passing: nil) { pending.finish($0) }
    } catch {
      pending.finish(.failure(error))
    }
    try await pending.value()
  }

  /// Closes the channel, which tells the engine to shut Android down. Safe to
  /// call more than once.
  public func close() { socket.close() }

  fileprivate static let version: UInt8 = 1
  private static let endKind: UInt8 = 3

  static func record(kind: UInt8, role: ConnectionRole, id: UInt64) -> [UInt8] {
    let (code, display, lease): (UInt8, UInt8, UInt32) =
      switch role {
      case .manager: (1, 255, 0)
      case .window(let lease): (2, UInt8(lease.display), lease.number)
      }
    return [version, kind, code, display] + .littleEndian(lease) + .littleEndian(id)
  }

  private func send(
    kind: UInt8, role: ConnectionRole, for requester: Requester, passing passed: OwnedDescriptor?,
    _ completion: @escaping Completion
  ) throws(EngineError) {
    // Sent under the lock, so the records go out in the order of their numbers.
    try requests.state.withLock { state throws(EngineError) in
      if passed != nil {
        let connections = state.waiting.values.filter { $0.passed != nil }
        let hasRoom =
          connections.count < Self.outstandingLimit
          && (requester == .manager
            || connections.count { $0.requester == .window } < Self.outstandingWindowLimit)
        // The engine's own word for no room, with the same advice.
        guard hasRoom else { throw .connectionRefused(result: 4) }
      }
      state.lastID += 1
      let id = state.lastID
      let time = state.times.add(.other)
      state.waiting[id] = Request(
        requester: requester, passed: passed, completion: completion, time: time)
      do throws(EngineError) {
        try socket.send(Self.record(kind: kind, role: role, id: id), passing: passed) {
          [requests] in requests.state.withLock { $0.times.sent(time) }
        }
      } catch {
        state.waiting[id] = nil
        state.times.answered(time)
        throw error
      }
    }
  }
}

/// The manager's own access to Android, for what it does on behalf of launchers.
/// It counts towards their share.
public final class LauncherErrands: ConnectionSource {
  private let channel: EngineChannel

  public init(_ channel: EngineChannel) { self.channel = channel }

  public func begin(_ kind: ConnectionKind) -> Pending<OwnedDescriptor> {
    let pending = Pending<OwnedDescriptor>()
    do throws(EngineError) {
      pending.finish(.success(try channel.open(kind, as: .manager, for: .window)))
    } catch {
      pending.finish(.failure(error))
    }
    return pending
  }
}

/// Holds a connection until it is handed over or nobody wants it.
private final class Holder: Sendable {
  private let held = Mutex<OwnedDescriptor?>(nil)

  func keep(_ descriptor: OwnedDescriptor) { held.withLock { $0 = descriptor } }
  func drop() { _ = take() }
  func take() -> OwnedDescriptor? {
    held.withLock { held in
      defer { held = nil }
      return held
    }
  }
}
