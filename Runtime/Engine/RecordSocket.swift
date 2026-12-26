#if canImport(Darwin)
  import Darwin
  import Dispatch
#else
  import Glibc
  // Linux Dispatch does not mark DispatchSourceRead as Sendable.
  @preconcurrency import Dispatch
#endif
import Synchronization

/// A descriptor that closes when nobody uses it any more.
public final class OwnedDescriptor: Sendable {
  private let value: Mutex<Int32?>

  public init(_ descriptor: Int32) { value = Mutex(descriptor) }

  /// Valid for as long as this object is, unless somebody took it.
  public var descriptor: Int32 { value.withLock { $0 ?? -1 } }

  /// Hands the descriptor to the caller, who then has to close it.
  public func take() -> Int32? {
    value.withLock { value in
      defer { value = nil }
      return value
    }
  }

  deinit { close() }

  public func close() {
    guard let descriptor = take() else { return }
    #if canImport(Darwin)
      Darwin.close(descriptor)
    #else
      Glibc.close(descriptor)
    #endif
  }

  /// Two connected sockets. Child processes don't inherit them, and a write
  /// after the other end closes fails instead of raising SIGPIPE.
  public static func socketPair() throws(EngineError) -> (OwnedDescriptor, OwnedDescriptor) {
    var pair: [Int32] = [-1, -1]
    #if canImport(Darwin)
      let type = SOCK_STREAM
    #else
      let type = Int32(SOCK_STREAM.rawValue)
    #endif
    guard socketpair(AF_UNIX, type, 0, &pair) == 0 else { throw .transport(code: errno) }
    let ends = (OwnedDescriptor(pair[0]), OwnedDescriptor(pair[1]))
    for descriptor in pair where !prepare(descriptor) { throw .transport(code: errno) }
    return ends
  }

  fileprivate static func prepare(_ descriptor: Int32) -> Bool {
    guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { return false }
    #if canImport(Darwin)
      var enabled: Int32 = 1
      return setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
    #else
      return true
    #endif
  }
}

/// A connected stream socket that carries records of 16 bytes. A descriptor can
/// go with each, and more bytes can follow one.
///
/// The owner must call `close()`. Until the connection ends, its dispatch
/// source keeps this object alive.
final class RecordSocket: Sendable {
  static let size = 16

  struct Record: Sendable {
    let bytes: [UInt8]
    let body: [UInt8]
    let descriptors: [OwnedDescriptor]
  }

  private let socket: OwnedDescriptor
  private let source: any DispatchSourceRead
  private let writes = DispatchQueue(label: "EngineClient.record.write", qos: .userInteractive)
  private let end = Mutex<EngineError?>(nil)
  private let stallLimit: Duration

  private struct Partial {
    var bytes: [UInt8] = []
    var descriptors: [OwnedDescriptor] = []
    /// How much follows the record, once all of the record is there.
    var body: Int?
  }
  /// Used on the read queue only.
  private let partial = Mutex(Partial())

  /// Calls the handlers on a private queue. `bodyLength` says how many bytes
  /// follow a record, or nil to end the connection. `onEnd` is called once, after
  /// the last record. An error thrown by `onRecord` ends the connection.
  init(
    _ socket: OwnedDescriptor, stallLimit: Duration = LinkLimits.linkStall,
    bodyLength: @escaping @Sendable ([UInt8]) -> Int? = { _ in 0 },
    onRecord: @escaping @Sendable (RecordSocket, Record) throws(EngineError) -> Void,
    onEnd: @escaping @Sendable (EngineError) -> Void
  ) {
    self.socket = socket
    self.stallLimit = stallLimit
    // macOS ignores MSG_DONTWAIT when it sends.
    socket.setNonBlocking()
    let reads = DispatchQueue(label: "EngineClient.record.read", qos: .userInteractive)
    source = DispatchSource.makeReadSource(fileDescriptor: socket.descriptor, queue: reads)
    source.setEventHandler { self.receive(bodyLength, onRecord) }
    source.setCancelHandler {
      self.partial.withLock { $0 = Partial() }
      onEnd(self.end.withLock { $0 } ?? .closed)
      // Close now, even if somebody keeps this object. On macOS a peer that is
      // blocked in a send wakes only then. Nothing can queue a write any more, so
      // this runs after the last one.
      self.writes.async { self.socket.close() }
    }
    source.activate()
  }

  /// Queues a record without waiting. The descriptor stays open until it is sent.
  /// Throws the reason if the connection has ended. Otherwise `onSent` runs once
  /// the record no longer waits here.
  func send(
    _ bytes: [UInt8], passing passed: OwnedDescriptor? = nil,
    onSent: (@Sendable () -> Void)? = nil
  ) throws(EngineError) {
    try end.withLock { end throws(EngineError) in
      if let end { throw end }
      writes.async {
        self.write(bytes, passing: passed)
        onSent?()
      }
    }
  }

  func close() { finish(.closed) }

  func finish(_ reason: EngineError) {
    end.withLock { end in
      guard end == nil else { return }
      end = reason
      // Tells a peer that reads. The cancel handler closes the descriptor.
      shutdown(socket.descriptor, Int32(SHUT_RDWR))
      source.cancel()
    }
  }

  private func write(_ bytes: [UInt8], passing passed: OwnedDescriptor?) {
    var sent = 0
    var stalled: SuspendingClock.Instant?
    while sent < bytes.count, end.withLock({ $0 == nil }) {
      // The descriptor goes with the first byte, and only once.
      let count = Self.send(
        bytes[sent...], passing: sent == 0 ? passed?.descriptor : nil, on: socket.descriptor)
      if count >= 0 {
        sent += count
        stalled = nil
        continue
      }
      switch errno {
      case EINTR: continue
      // The other side reads slowly, or macOS is briefly out of socket buffers.
      case EAGAIN, ENOBUFS:
        let since = stalled ?? .now
        stalled = since
        guard SuspendingClock.now - since < stallLimit else {
          return finish(.noReply(command: "a connection that nobody reads"))
        }
        usleep(1000)
      case EPIPE, ECONNRESET: return finish(.disconnected)
      case let code: return finish(.transport(code: code))
      }
    }
  }

  private func receive(
    _ bodyLength: ([UInt8]) -> Int?, _ onRecord: (RecordSocket, Record) throws(EngineError) -> Void
  ) {
    guard end.withLock({ $0 == nil }) else { return }
    // Never read past one record, or descriptors of the next would count as its own.
    let wanted = partial.withLock { Self.size + ($0.body ?? 0) - $0.bytes.count }
    let (count, code, bytes, descriptors) = Self.receive(min(wanted, 1 << 16), from: socket.descriptor)
    if count < 0 {
      if code == EAGAIN || code == EINTR { return }
      return finish(code == ECONNRESET ? .disconnected : .transport(code: code))
    }
    if count == 0 { return finish(.disconnected) }
    enum Step { case wait, done(Record), refuse }
    let step = partial.withLock { partial -> Step in
      partial.bytes += bytes
      partial.descriptors += descriptors
      if partial.body == nil, partial.bytes.count == Self.size {
        guard let length = bodyLength(partial.bytes) else { return .refuse }
        partial.body = length
      }
      guard let body = partial.body, partial.bytes.count == Self.size + body else { return .wait }
      defer { partial = Partial() }
      return .done(
        Record(
          bytes: Array(partial.bytes.prefix(Self.size)), body: Array(partial.bytes.dropFirst(Self.size)),
          descriptors: partial.descriptors))
    }
    switch step {
    case .wait: return
    case .refuse: finish(.protocolViolation(line: "A record of the wrong kind or length"))
    case .done(let record):
      do throws(EngineError) { try onRecord(self, record) } catch { finish(error) }
    }
  }

  // MARK: Descriptors beside bytes

  // CMSG_LEN, CMSG_SPACE and CMSG_NXTHDR, which Swift can't import.
  #if canImport(Darwin)
    private static let alignment = 4
  #else
    private static let alignment = 8
  #endif
  private static func aligned(_ size: Int) -> Int { (size + alignment - 1) / alignment * alignment }
  private static let header = aligned(MemoryLayout<cmsghdr>.size)

  private static func send(
    _ bytes: ArraySlice<UInt8>, passing passed: Int32?, on socket: Int32
  ) -> Int {
    #if canImport(Darwin)
      let flags = Int32(MSG_DONTWAIT)
    #else
      let flags = Int32(MSG_DONTWAIT | MSG_NOSIGNAL)
    #endif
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

  /// macOS refuses to send more than 2 KiB of descriptors at once. Any that did
  /// not fit here would stay open in this process without a name.
  private static let rights = 4096

  private static func receive(
    _ size: Int, from socket: Int32
  ) -> (count: Int, code: Int32, bytes: [UInt8], descriptors: [OwnedDescriptor]) {
    var bytes = [UInt8](repeating: 0, count: size)
    var descriptors: [OwnedDescriptor] = []
    let (count, code) = bytes.withUnsafeMutableBytes { bytes in
      withUnsafeTemporaryAllocation(byteCount: rights, alignment: 8) { control -> (Int, Int32) in
        var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
        return withUnsafeMutablePointer(to: &part) { part in
          var message = msghdr()
          message.msg_iov = part
          message.msg_iovlen = 1
          message.msg_control = control.baseAddress
          message.msg_controllen = numericCast(control.count)
          let count = recvmsg(socket, &message, Int32(MSG_DONTWAIT))
          guard count >= 0 else { return (count, errno) }
          var offset = 0
          let end = Int(message.msg_controllen)
          while offset + header <= end {
            let entry = control.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
            let length = Int(entry.cmsg_len)
            guard length >= header, offset + length <= end else { break }
            if entry.cmsg_level == SOL_SOCKET, entry.cmsg_type == Int32(SCM_RIGHTS) {
              for place in stride(from: offset + header, to: offset + length, by: 4) {
                let descriptor = control.loadUnaligned(fromByteOffset: place, as: Int32.self)
                // Fails for a file, which has no socket option to set.
                _ = OwnedDescriptor.prepare(descriptor)
                descriptors.append(OwnedDescriptor(descriptor))
              }
            }
            offset += aligned(length)
          }
          return (count, 0)
        }
      }
    }
    return (count, code, Array(bytes.prefix(max(count, 0))), descriptors)
  }
}

extension [UInt8] {
  /// The little-endian number at the end of every record.
  var recordID: UInt64 { self[8..<16].reversed().reduce(0) { $0 << 8 | UInt64($1) } }

  static func littleEndian(_ value: some FixedWidthInteger) -> [UInt8] {
    Swift.withUnsafeBytes(of: value.littleEndian) { Array($0) }
  }
}
