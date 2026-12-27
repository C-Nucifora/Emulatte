#if canImport(Darwin)
  import Darwin
  import Dispatch
#else
  import Glibc
  // Linux Dispatch does not mark every type as Sendable.
  @preconcurrency import Dispatch
#endif
import Synchronization

/// What a launcher asks of the manager on its private link. It never names its
/// panel, its app or its role, because the manager knows them.
public enum LinkRequest: Sendable {
  case freePanels
  case panel
  case control
  case guest
  case launch
  case importFile(OwnedDescriptor)
  /// Offers the files imported since the last drop, or this text.
  case deliver(text: String?)
  case cancelDrop
}

/// Why the manager refused, beside the engine's own results up to 5.
public enum LinkRefusal: UInt8, Error, Sendable {
  case notReady = 16
  case locked = 17
  case notInstalled = 18
  case cannotOpen = 19
  case noPanel = 20
  case failed = 21
  /// The launcher has `LauncherConnection.waitingLimit` requests open.
  case tooMany = 22
  /// The last window of this panel hasn't closed completely.
  case panelBusy = 23
  /// The engine doesn't answer. Open windows go on.
  case engineStalled = 24
  /// The launcher and the manager speak different versions of the link.
  case otherVersion = 25

  public static let stalledText =
    "Android isn’t responding. Wait a moment or restart Android to open more windows."

  /// What a person can do about any refused connection. The engine's own results
  /// are below 16. The number goes to the log.
  public static func text(for result: UInt8) -> String {
    switch (LinkRefusal(rawValue: result), result) {
    case (.tooMany, _):
      "Emulatte is still working on this app’s earlier requests. Wait a moment and try again. If that doesn’t help, quit this app and open it again."
    case (.notReady, _): "Android isn’t ready. Wait a moment and try again."
    case (.notInstalled, _): "This app is no longer installed in Android."
    case (.cannotOpen, _): "This app can’t open this content."
    case (.locked, _): "Android is locked. Unlock it in the Android System window and try again."
    case (.panelBusy, _):
      "The last window on this Android display hasn’t closed yet. Quit this app and open it again."
    case (.engineStalled, _): stalledText
    case (.otherVersion, _):
      "This app and Emulatte are different versions. Quit this app and open it again. If that doesn’t help, quit Emulatte and open it again too."
    // 5 is the engine's word for the same thing.
    case (.noPanel, _), (_, 5):
      "This window is no longer connected to Android. Quit this app and open it again."
    case (_, 4):
      "Too many connections to Android are open. Close an app window and try again."
    default:
      "Android refused the connection. Try again. If that doesn’t help, restart Android."
    }
  }
}

public enum LinkAnswer: Sendable {
  case done
  /// The panels in use, from 1 to 15.
  case panels(Set<Int>)
  case connection(OwnedDescriptor)
  case refused(UInt8)

  public static func refused(_ reason: LinkRefusal) -> Self { .refused(reason.rawValue) }
}

/// The format of the private link. `Docs/Design/Admission.md` has the details.
///
/// From version 2 on, every version keeps the places of the version, the result,
/// the length and the ID, and answers another version with `otherVersion`. Version
/// 1 did neither, and never shipped.
enum LinkRecord {
  /// 2 added the launcher's deadline.
  static let version: UInt8 = 2
  /// The guest takes no longer request than this. `Docs/Design/Admission.md` lists it.
  static let maximumText = 1 << 20

  /// `deadline` is when the launcher stops waiting, if it does.
  static func bytes(
    of request: LinkRequest, id: UInt64, deadline: SuspendingClock.Instant? = nil
  ) -> [UInt8] {
    let (kind, text): (UInt8, String?) =
      switch request {
      case .freePanels: (1, nil)
      case .panel: (2, nil)
      case .control: (3, nil)
      case .guest: (4, nil)
      case .launch: (5, nil)
      case .importFile: (6, nil)
      case .deliver(let text): (7, text)
      case .cancelDrop: (8, nil)
      }
    let body = Array((text ?? "").utf8)
    return [version, kind] + .littleEndian(deadline.map(ticks) ?? 0)
      + .littleEndian(UInt32(body.count)) + .littleEndian(id) + body
  }

  /// The launcher has the connection that came with the answer to `id`. This gets no
  /// answer itself. `LauncherConnection.Waiting` says why the manager has to know.
  static func received(_ id: UInt64) -> [UInt8] {
    [version, receivedKind, 0, 0, 0, 0, 0, 0] + .littleEndian(id)
  }
  static let receivedKind: UInt8 = 9

  /// Hundredths of a second on the clock that both processes share. The 16 bits
  /// repeat after 11 minutes, so they only compare times that are close.
  private static func ticks(_ instant: SuspendingClock.Instant) -> UInt16 {
    let left = Int64((instant - .now) / .milliseconds(10))
    let ticks = UInt16(truncatingIfNeeded: now + left)
    // 0 says that the launcher waits as long as it takes.
    return ticks == 0 ? 1 : ticks
  }

  private static var now: Int64 {
    var time = timespec()
    #if canImport(Darwin)
      // Stops while the Mac sleeps, as SuspendingClock does.
      clock_gettime(CLOCK_UPTIME_RAW, &time)
    #else
      clock_gettime(CLOCK_MONOTONIC, &time)
    #endif
    return Int64(time.tv_sec) * 100 + Int64(time.tv_nsec) / 10_000_000
  }

  /// How long the launcher says that it still waits, or nil without an end. It
  /// can write anything here, so only `budget` counts.
  static func timeLeft(_ bytes: [UInt8]) -> Duration? {
    let ticks = UInt16(bytes[2]) | UInt16(bytes[3]) << 8
    guard ticks != 0 else { return nil }
    let left = Int16(bitPattern: ticks &- UInt16(truncatingIfNeeded: now))
    return .milliseconds(max(0, Int(left)) * 10)
  }

  /// How long the manager works on a request. A launcher can make this shorter
  /// than usual, but not longer. Only a file may take as long as it needs.
  static func budget(for request: LinkRequest, _ bytes: [UInt8]) -> Duration? {
    let left = timeLeft(bytes)
    guard let usual = request.limit else { return left }
    return min(left ?? usual, usual)
  }

  /// How much text follows, or nil if a launcher would never send this.
  static func bodyLength(_ bytes: [UInt8]) -> Int? {
    let length = bytes[4..<8].reversed().reduce(0) { $0 << 8 | Int($1) }
    guard bytes.recordID != 0, length <= maximumText else { return nil }
    // It gets a refusal that says so.
    if bytes[0] != version { return length }
    guard 1...receivedKind ~= bytes[1], length == 0 || bytes[1] == 7 else { return nil }
    return length
  }

  static func request(_ record: RecordSocket.Record) -> LinkRequest? {
    let kind = record.bytes[1]
    guard record.descriptors.count == (kind == 6 ? 1 : 0) else { return nil }
    switch kind {
    case 1: return .freePanels
    case 2: return .panel
    case 3: return .control
    case 4: return .guest
    case 5: return .launch
    case 6: return .importFile(record.descriptors[0])
    case 7:
      if record.body.isEmpty { return .deliver(text: nil) }
      return String(validating: record.body, as: UTF8.self).map { .deliver(text: $0) }
    case 8: return .cancelDrop
    default: return nil
    }
  }

  static func bytes(of answer: LinkAnswer, id: UInt64) -> [UInt8] {
    var result: UInt8 = 0
    var mask: UInt16 = 0
    switch answer {
    case .done, .connection: break
    case .panels(let used): for panel in used where 1...15 ~= panel { mask |= 1 << panel }
    case .refused(let code): result = code
    }
    return [version, result] + .littleEndian(mask) + [0, 0, 0, 0] + .littleEndian(id)
  }
}

/// The manager's end of one launcher's link.
public final class LauncherConnection: Sendable {
  /// Answers one request, once, from any thread. Later answers do nothing.
  public final class Reply: Sendable {
    private struct State {
      var send: (@Sendable (LinkAnswer) -> Void)?
      var isLate = false
      var stop: (@Sendable () -> Void)?
    }
    /// One lock, so that the end of the time can't fall between two steps.
    private let state: Mutex<State>

    init(_ send: @escaping @Sendable (LinkAnswer) -> Void) { state = Mutex(State(send: send)) }

    /// Calls this if the launcher's time runs out before the answer, at once if it
    /// has. The launcher has a refusal then.
    public func whenLate(_ stop: @escaping @Sendable () -> Void) {
      let isLate = state.withLock { state in
        if state.send != nil { state.stop = stop }
        return state.isLate
      }
      if isLate { stop() }
    }

    fileprivate func expire(after limit: Duration, _ later: Later) {
      later(limit) { [weak self] in self?.expire() }
    }

    fileprivate func expire() {
      let old = state.withLock { state -> State in
        let old = state
        if old.send != nil { state = State(isLate: true) }
        return old
      }
      old.send?(.refused(.notReady))
      old.stop?()
    }

    public func callAsFunction(_ answer: LinkAnswer) {
      let send = state.withLock { state in
        defer {
          state.send = nil
          state.stop = nil
        }
        return state.send
      }
      send?(answer)
    }

    /// A request that nobody answered must not leave the launcher waiting.
    deinit { self(.refused(.failed)) }
  }

  /// How many requests of one launcher can wait for an answer, or for the launcher
  /// to read it and to say that it has the connection. A launcher has 13 at most when
  /// everything happens at once. More would let one that misbehaves use up the
  /// manager's memory and open files. `LauncherLinks` allows it only one link.
  public static let waitingLimit = 64

  enum Admission: Equatable {
    case admit, refuse
    /// It doesn't even read the refusals.
    case close

    /// `waiting` includes the request that has just arrived.
    init(waiting: Int) {
      self =
        waiting <= LauncherConnection.waitingLimit
        ? .admit : waiting <= 2 * LauncherConnection.waitingLimit ? .refuse : .close
    }
  }

  private let socket: RecordSocket

  /// `onRequest` runs on a private queue, in the order of the requests. Answers
  /// can go out in another order. `onEnd` is called once, after the last request, with
  /// the reason.
  ///
  /// A request whose launcher is about to give up is refused `margin` before that,
  /// so the person gets a reason. One that has no time left when it arrives never
  /// reaches `onRequest`, except the end of a drop. The time counts from the arrival,
  /// and so covers everything that `onRequest` does with it.
  public convenience init(
    _ descriptor: OwnedDescriptor, margin: Duration = LinkLimits.margin,
    onRequest: @escaping @Sendable (LinkRequest, Reply) -> Void,
    onEnd: @escaping @Sendable (EngineError) -> Void
  ) {
    self.init(descriptor, margin: margin, later: runLater, onRequest: onRequest, onEnd: onEnd)
  }

  /// `onAnswer` hears each answer before it goes into the queue. Only tests ask for it.
  init(
    _ descriptor: OwnedDescriptor, margin: Duration = LinkLimits.margin, later: @escaping Later,
    onAnswer: @escaping @Sendable (LinkAnswer) -> Void = { _ in },
    onRequest: @escaping @Sendable (LinkRequest, Reply) -> Void,
    onEnd: @escaping @Sendable (EngineError) -> Void
  ) {
    let waiting = Waiting()
    socket = RecordSocket(
      descriptor, bodyLength: LinkRecord.bodyLength,
      onRecord: { socket, record throws(EngineError) in
        if record.bytes[0] == LinkRecord.version, record.bytes[1] == LinkRecord.receivedKind {
          guard record.descriptors.isEmpty, waiting.received(record.bytes.recordID) else {
            throw .protocolViolation(line: "A launcher that has a connection nobody sent")
          }
          return
        }
        let admission = Admission(waiting: waiting.add(1))
        guard admission != .close else {
          throw .protocolViolation(line: "A launcher that sends without reading")
        }
        let id = record.bytes.recordID
        let request = LinkRecord.request(record)
        let isOurVersion = record.bytes[0] == LinkRecord.version
        // Before there is a `Reply`, which would send a refusal as it goes.
        if isOurVersion, request == nil {
          throw .protocolViolation(line: "A request that no launcher makes")
        }
        let reply = Reply {
          onAnswer($0)
          Self.send($0, id: id, on: socket, waiting)
        }
        guard isOurVersion, let request else { return reply(.refused(.otherVersion)) }
        var starts = true
        if admission == .refuse {
          reply(.refused(.tooMany))
          starts = false
        } else if let budget = LinkRecord.budget(for: request, record.bytes) {
          starts = budget > margin
          if starts { reply.expire(after: budget - margin, later) } else { reply.expire() }
        }
        // This one only ends things. Without it, the files that have arrived would
        // go with the next drop.
        if case .cancelDrop = request { starts = true }
        if starts { onRequest(request, reply) }
      },
      onEnd: { reason in
        waiting.end()
        onEnd(reason)
      })
  }

  deinit { socket.close() }

  public func close() { socket.close() }

  /// What the launcher has asked for and doesn't have yet.
  ///
  /// The manager keeps its copy of a connection until the launcher says that it has
  /// it. macOS doesn't look at whoever still waits to receive a socket. If the sender
  /// has closed its copy, `unp_gc` in XNU's bsd/kern/uipc_usrreq.c takes the socket
  /// for abandoned and flushes it. It then arrives dead, with everything written to
  /// it lost and no error at the other end. That happens whenever any program closes
  /// a local socket at the wrong moment. A Mac lost one in eleven that way.
  private final class Waiting: Sendable {
    private struct State {
      var count = 0
      /// By request. A launcher may repeat a number, which only confuses itself.
      var held: [UInt64: [OwnedDescriptor]] = [:]
      var isOver = false
    }
    private let state = Mutex(State())

    @discardableResult func add(_ change: Int) -> Int {
      state.withLock { state in
        state.count += change
        return state.count
      }
    }

    /// There is no time limit. A launcher that never answers this has fewer requests
    /// left for itself, and `end` closes what it leaves behind.
    func hold(_ connection: OwnedDescriptor, for id: UInt64) {
      state.withLock { if !$0.isOver { $0.held[id, default: []].append(connection) } }
    }

    /// False if nothing was sent for this request, or if the launcher said so before.
    func received(_ id: UInt64) -> Bool {
      // Closes outside the lock, when the last user of the connection lets go.
      let connection = state.withLock { state -> OwnedDescriptor? in
        guard let connection = state.held[id]?.popLast() else { return nil }
        if state.held[id]?.isEmpty == true { state.held[id] = nil }
        state.count -= 1
        return connection
      }
      return connection != nil
    }

    /// The link is over, so nobody can receive anything any more.
    func end() {
      let held = state.withLock { state in
        state.isOver = true
        defer { state.held = [:] }
        return state.held
      }
      withExtendedLifetime(held) {}
    }
  }

  private static func send(
    _ answer: LinkAnswer, id: UInt64, on socket: RecordSocket, _ waiting: Waiting
  ) {
    let bytes = LinkRecord.bytes(of: answer, id: id)
    // Sending fails only if the launcher is gone, and then nobody waits.
    guard case .connection(let connection) = answer else {
      try? socket.send(bytes) { waiting.add(-1) }
      return
    }
    // First, because the launcher can be quick. It counts until `received`.
    waiting.hold(connection, for: id)
    try? socket.send(bytes, passing: connection)
  }
}

/// A launcher's end of its link. This is its only way to the engine and to Android.
public final class ManagerLink: Sendable {
  public typealias Completion = @Sendable (Result<LinkAnswer, EngineError>) -> Void

  private final class Requests: Sendable {
    struct State {
      var lastID: UInt64 = 0
      var waiting: [UInt64: (request: LinkRequest, completion: Completion)] = [:]
    }
    let state = Mutex(State())

    func answer(_ record: RecordSocket.Record, on socket: RecordSocket) throws(EngineError) {
      let bytes = record.bytes
      let waiting = state.withLock { $0.waiting.removeValue(forKey: bytes.recordID) }
      if bytes[0] != LinkRecord.version, let waiting {
        return waiting.completion(.success(.refused(.otherVersion)))
      }
      guard bytes[0] == LinkRecord.version, let (request, completion) = waiting,
        let answer = Self.read(bytes, record.descriptors, for: request)
      else {
        let error = EngineError.protocolViolation(line: "An unexpected answer from Emulatte")
        waiting?.completion(.failure(error))
        throw error
      }
      // Also if nobody waits for it any more. Before `completion`, so that it goes
      // out ahead of whatever that asks for next. Fails only if the link is over.
      if case .connection = answer { try? socket.send(LinkRecord.received(bytes.recordID)) }
      completion(.success(answer))
    }

    private static func read(
      _ bytes: [UInt8], _ descriptors: [OwnedDescriptor], for request: LinkRequest
    ) -> LinkAnswer? {
      if bytes[1] != 0 { return descriptors.isEmpty ? .refused(bytes[1]) : nil }
      switch request {
      case .control, .guest: return descriptors.count == 1 ? .connection(descriptors[0]) : nil
      case .freePanels:
        let mask = UInt16(bytes[2]) | UInt16(bytes[3]) << 8
        return descriptors.isEmpty ? .panels(Set((1...15).filter { mask & 1 << $0 != 0 })) : nil
      default: return descriptors.isEmpty ? .done : nil
      }
    }

    func end(_ reason: EngineError) {
      let waiting = state.withLock { state in
        defer { state.waiting = [:] }
        return state.waiting
      }
      for request in waiting.values { request.completion(.failure(reason)) }
    }
  }

  private let requests = Requests()
  private let socket: RecordSocket
  private let later: Later

  /// `onEnd` is called once, on a private queue. The manager ends the link when
  /// Android stops, or when it no longer trusts this launcher.
  public convenience init(
    _ descriptor: OwnedDescriptor, onEnd: @escaping @Sendable (EngineError) -> Void
  ) {
    self.init(descriptor, later: runLater, onEnd: onEnd)
  }

  init(
    _ descriptor: OwnedDescriptor, later: @escaping Later,
    onEnd: @escaping @Sendable (EngineError) -> Void
  ) {
    self.later = later
    socket = RecordSocket(
      descriptor,
      onRecord: { [requests] socket, record throws(EngineError) in
        try requests.answer(record, on: socket)
      },
      onEnd: { [requests] reason in
        requests.end(reason)
        onEnd(reason)
      })
  }

  deinit { socket.close() }

  public func close() { socket.close() }

  /// Sends a request without waiting. `completion` is called once, on an
  /// arbitrary thread, or never if the manager doesn't answer. `begin` has a limit.
  public func post(
    _ request: LinkRequest, deadline: SuspendingClock.Instant? = nil,
    completion: @escaping Completion
  ) {
    do throws(EngineError) {
      if case .deliver(let text?) = request, text.isEmpty || text.utf8.count > LinkRecord.maximumText {
        throw .invalidCommand("The text is empty or longer than 1 MiB.")
      }
      var file: OwnedDescriptor?
      if case .importFile(let descriptor) = request { file = descriptor }
      // Sent under the lock, so the requests go out in the order of their numbers.
      try requests.state.withLock { state throws(EngineError) in
        state.lastID += 1
        let id = state.lastID
        state.waiting[id] = (request, completion)
        do throws(EngineError) {
          try socket.send(
            LinkRecord.bytes(of: request, id: id, deadline: deadline), passing: file)
        } catch {
          state.waiting[id] = nil
          throw error
        }
      }
    } catch {
      completion(.failure(error))
    }
  }

  /// Whoever waits can give up. The manager's answer is then dropped when it
  /// comes, with any connection in it.
  public func begin(_ request: LinkRequest, within limit: Duration? = nil) -> Pending<LinkAnswer> {
    let pending = Pending<LinkAnswer>()
    let limit = limit ?? request.limit
    post(request, deadline: limit.map { .now + $0 }) { pending.finish($0) }
    if let limit { pending.expire(after: limit, "Emulatte", later) }
    return pending
  }

  public func ask(_ request: LinkRequest) async throws -> LinkAnswer {
    try await begin(request).value()
  }
}

extension LinkRequest {
  /// Nil for a file, which can take as long as it is large.
  var limit: Duration? {
    switch self {
    case .control, .guest: LinkLimits.connection
    case .panel: LinkLimits.panel
    case .freePanels, .launch, .deliver, .cancelDrop: LinkLimits.android
    case .importFile: nil
    }
  }
}

extension ManagerLink: ConnectionSource {
  public func begin(_ kind: ConnectionKind) -> Pending<OwnedDescriptor> {
    let answer = begin(kind == .control ? LinkRequest.control : .guest)
    let connection = Pending<OwnedDescriptor>()
    answer.whenFinished { outcome in
      switch outcome {
      case .success(.connection(let descriptor)): connection.finish(.success(descriptor))
      case .success(.refused(let code)):
        connection.finish(.failure(.connectionRefused(result: code)))
      case .failure(let error): connection.finish(.failure(error))
      default: connection.finish(.failure(.disconnected))
      }
    }
    return connection
  }
}

extension ConnectionRole {
  /// The role of a window's request to Android. An older image has one port for
  /// everybody, and then the window can only use the manager's. Nil until Android
  /// has said which it is.
  public static func guest(of lease: WindowLease, hasWindowPort: Bool?) -> ConnectionRole? {
    hasWindowPort.map { $0 ? .window(lease) : .manager }
  }
}
