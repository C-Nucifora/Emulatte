#if canImport(Darwin)
  import Darwin
  import Dispatch
#else
  import Glibc
  // Linux Dispatch does not mark DispatchSourceRead as Sendable.
  @preconcurrency import Dispatch
#endif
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

  private struct Request {
    /// Our copy of the engine's end. Something must own it while it is in flight.
    var passed: Int32?
    let completion: Completion
  }

  private struct State {
    var lastID: UInt64 = 0
    var waiting: [UInt64: Request] = [:]
    var end: EngineError?
  }

  private let descriptor: Int32
  private let source: any DispatchSourceRead
  private let writes = DispatchQueue(label: "EngineChannel.write", qos: .userInteractive)
  private let state = Mutex(State())
  /// The start of an answer whose rest has not arrived. Used on the read queue only.
  private let partial = Mutex<[UInt8]>([])

  /// Makes the channel. Give `engineEnd` to the engine as its standard input,
  /// then close it. While a copy is open here, the engine's exit goes unnoticed.
  public static func make() throws(EngineError) -> (channel: EngineChannel, engineEnd: Int32) {
    let pair = try socketPair()
    return (EngineChannel(descriptor: pair.0), pair.1)
  }

  private init(descriptor: Int32) {
    self.descriptor = descriptor
    let reads = DispatchQueue(label: "EngineChannel.read", qos: .userInteractive)
    source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: reads)
    // The source keeps this object alive until the channel ends.
    source.setEventHandler { self.receive() }
    source.setCancelHandler {
      // Nothing can queue a write any more, so this runs after the last one.
      self.writes.async { closeDescriptor(self.descriptor) }
    }
    source.activate()
  }

  /// Makes a connection and passes its other end to the engine. The caller owns
  /// the descriptor that this returns.
  ///
  /// This doesn't wait. What is written before the engine accepts is read later.
  /// If the engine refuses, the connection ends. `completion` is called once, on
  /// an arbitrary thread. The first answer comes only after the engine has set up
  /// Android's devices, so there is no time limit.
  public func open(
    _ kind: ConnectionKind, as role: ConnectionRole, completion: @escaping Completion = { _ in }
  ) throws(EngineError) -> Int32 {
    let (own, passed) = try Self.socketPair()
    do throws(EngineError) {
      try send(kind: kind.rawValue, role: role, passing: passed, completion)
    } catch {
      closeDescriptor(own)
      closeDescriptor(passed)
      throw error
    }
    return own
  }

  /// Ends every connection of this lease and of earlier ones of its display.
  /// Returns once they have all ended. Only then may another window have the display.
  public func end(_ lease: WindowLease) async throws {
    try await withCheckedThrowingContinuation { continuation in
      do throws(EngineError) {
        try send(kind: Self.endKind, role: .window(lease), passing: nil) {
          continuation.resume(with: $0)
        }
      } catch {
        continuation.resume(throwing: error)
      }
    }
  }

  /// Closes the channel, which tells the engine to shut Android down. Safe to
  /// call more than once.
  public func close() { finish(.closed) }

  // MARK: Records

  private static let version: UInt8 = 1
  private static let endKind: UInt8 = 3
  private static let size = 16

  static func record(kind: UInt8, role: ConnectionRole, id: UInt64) -> [UInt8] {
    let (code, display, lease): (UInt8, UInt8, UInt32) =
      switch role {
      case .manager: (1, 255, 0)
      case .window(let lease): (2, UInt8(lease.display), lease.number)
      }
    return [version, kind, code, display]
      + withUnsafeBytes(of: lease.littleEndian, Array.init)
      + withUnsafeBytes(of: id.littleEndian, Array.init)
  }

  private func send(
    kind: UInt8, role: ConnectionRole, passing passed: Int32?, _ completion: @escaping Completion
  ) throws(EngineError) {
    try state.withLock { state throws(EngineError) in
      if let end = state.end { throw end }
      state.lastID += 1
      let id = state.lastID
      state.waiting[id] = Request(passed: passed, completion: completion)
      let record = Self.record(kind: kind, role: role, id: id)
      writes.async { self.write(record, id: id) }
    }
  }

  private func write(_ record: [UInt8], id: UInt64) {
    var sent = 0
    while sent < record.count {
      // Taken under the lock, because the end of the channel closes the copy.
      let (count, code) = state.withLock { state -> (Int, Int32) in
        guard state.end == nil, let request = state.waiting[id] else { return (0, ECANCELED) }
        // The descriptor goes with the first byte, and only once.
        let count = sendPart(
          record[sent...], passing: sent == 0 ? request.passed : nil, on: descriptor)
        return (count, count < 0 ? errno : 0)
      }
      if count > 0 {
        sent += count
        continue
      }
      switch code {
      case EINTR: continue
      // The engine reads slowly, or macOS is briefly out of socket buffers.
      case EAGAIN, ENOBUFS: usleep(1000)
      case ECANCELED: return
      case EPIPE, ECONNRESET: return finish(.disconnected)
      default: return finish(.transport(code: code))
      }
    }
  }

  private func receive() {
    var buffer = [UInt8](repeating: 0, count: 64 * Self.size)
    let count = recv(descriptor, &buffer, buffer.count, Int32(MSG_DONTWAIT))
    if count < 0 {
      let code = errno
      if code == EAGAIN || code == EINTR { return }
      return finish(code == ECONNRESET ? .disconnected : .transport(code: code))
    }
    if count == 0 { return finish(.disconnected) }
    let answers = partial.withLock { partial -> [[UInt8]] in
      partial += buffer[..<count]
      let whole = partial.count / Self.size * Self.size
      defer { partial.removeFirst(whole) }
      return stride(from: 0, to: whole, by: Self.size).map { Array(partial[$0..<$0 + Self.size]) }
    }
    for answer in answers {
      let id = answer[8...].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
      let request = state.withLock { state -> Request? in
        answer[0] == Self.version ? state.waiting.removeValue(forKey: id) : nil
      }
      guard let request else {
        return finish(.protocolViolation(line: answer.map(String.init).joined(separator: " ")))
      }
      if let passed = request.passed { closeDescriptor(passed) }
      request.completion(
        answer[1] == 0 ? .success(()) : .failure(.connectionRefused(result: answer[1])))
    }
  }

  private func finish(_ reason: EngineError) {
    let waiting = state.withLock { state -> [Request] in
      guard state.end == nil else { return [] }
      state.end = reason
      shutdown(descriptor, Int32(SHUT_RDWR))
      source.cancel()
      defer { state.waiting = [:] }
      return Array(state.waiting.values)
    }
    for request in waiting {
      if let passed = request.passed { closeDescriptor(passed) }
      request.completion(.failure(reason))
    }
  }

  // MARK: Sockets

  /// Two connected sockets. Child processes don't inherit them, and a write
  /// after the other end closes fails instead of raising SIGPIPE.
  private static func socketPair() throws(EngineError) -> (Int32, Int32) {
    var pair: [Int32] = [-1, -1]
    #if canImport(Darwin)
      guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw .transport(code: errno) }
      for descriptor in pair {
        var enabled: Int32 = 1
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
          setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            == 0
        else {
          let code = errno
          for descriptor in pair { closeDescriptor(descriptor) }
          throw .transport(code: code)
        }
      }
    #else
      let type = Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue)
      guard socketpair(AF_UNIX, type, 0, &pair) == 0 else { throw .transport(code: errno) }
    #endif
    return (pair[0], pair[1])
  }
}

/// Sends bytes without waiting, with at most one descriptor beside them.
func sendPart(_ bytes: ArraySlice<UInt8>, passing passed: Int32?, on socket: Int32) -> Int {
  #if canImport(Darwin)
    let flags = Int32(MSG_DONTWAIT)
    let alignment = 4
  #else
    let flags = Int32(MSG_DONTWAIT | MSG_NOSIGNAL)
    let alignment = 8
  #endif
  // CMSG_LEN and CMSG_SPACE, which Swift can't import.
  func aligned(_ size: Int) -> Int { (size + alignment - 1) / alignment * alignment }
  let header = aligned(MemoryLayout<cmsghdr>.size)
  let length = header + MemoryLayout<Int32>.size
  return withUnsafeTemporaryAllocation(byteCount: aligned(length), alignment: 8) { control in
    control.initializeMemory(as: UInt8.self, repeating: 0)
    return bytes.withUnsafeBytes { bytes in
      var part = iovec(
        iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count)
      return withUnsafeMutablePointer(to: &part) { part in
        var message = msghdr()
        message.msg_iov = part
        message.msg_iovlen = 1
        if let passed {
          var rights = cmsghdr()
          rights.cmsg_len = numericCast(length)
          rights.cmsg_level = SOL_SOCKET
          rights.cmsg_type = Int32(SCM_RIGHTS)
          control.storeBytes(of: rights, as: cmsghdr.self)
          control.storeBytes(of: passed, toByteOffset: header, as: Int32.self)
          message.msg_control = control.baseAddress
          message.msg_controllen = numericCast(control.count)
        }
        return sendmsg(socket, &message, flags)
      }
    }
  }
}

private func closeDescriptor(_ descriptor: Int32) {
  #if canImport(Darwin)
    Darwin.close(descriptor)
  #else
    Glibc.close(descriptor)
  #endif
}
