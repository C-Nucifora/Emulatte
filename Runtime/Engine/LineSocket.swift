#if canImport(Darwin)
  import Darwin
  import Dispatch
#else
  import Glibc
  // Linux Dispatch does not mark DispatchSourceRead as Sendable.
  @preconcurrency import Dispatch
#endif
import Synchronization

/// A connected Unix stream socket that carries lines of text.
///
/// The owner must call `close()`. Until the connection ends, its dispatch
/// source keeps this object alive.
package final class LineSocket: Sendable {
  static let lineBytes = 1 << 20
  typealias LineHandler = @Sendable (String) throws(EngineError) -> Void
  typealias EndHandler = @Sendable (EngineError) -> Void

  #if canImport(Darwin)
  /// The process at the other end, or nil if it had already gone. Read early,
  /// since a process ID can be reused later. The manager made both ends of a
  /// passed connection, so there this is nil until the engine has answered.
  var peer: audit_token_t? { knownPeer.withLock { $0 } }
  private let knownPeer: Mutex<audit_token_t?>
  #endif
  private let descriptor: Int32
  private let source: any DispatchSourceRead
  private let writes = DispatchQueue(label: "EngineClient.write", qos: .userInteractive)
  /// Why the connection ended, or nil while it is open.
  private let end = Mutex<EngineError?>(nil)
  /// Bytes of a line whose ending has not arrived. Used on the read queue only.
  // Nil discards the rest of a rejected line up to the next newline.
  private let partial = Mutex<[UInt8]?>([])

  /// Takes over the connection and calls the handlers on a private queue. An error thrown by
  /// `onLine` ends the connection. `onEnd` is called once, after the last line.
  init(
    connection: EngineConnection,
    keepLine: @escaping @Sendable (Int) -> Bool = { $0 <= LineSocket.lineBytes },
    onLine: @escaping LineHandler, onEnd: @escaping EndHandler
  ) {
    descriptor = connection.descriptor
    #if canImport(Darwin)
      knownPeer = Mutex(connection.isPassed ? nil : EnginePeer.token(of: connection.descriptor))
    #endif
    let reads = DispatchQueue(label: "EngineClient.read", qos: .userInteractive)
    source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: reads)
    source.setEventHandler { self.receive(onLine, keepLine: keepLine) }
    source.setCancelHandler {
      onEnd(self.end.withLock { $0 } ?? .closed)
      // Nothing can queue a write any more, so this runs after the last one.
      self.writes.async { Self.closeSocket(self.descriptor) }
    }
    source.activate()
  }

  /// Queues a line without waiting. Lines go out in the order of the calls.
  /// Does nothing once the connection has ended. `onSent` runs once the line no
  /// longer waits here.
  func send(_ line: String, onSent: (@Sendable () -> Void)? = nil) {
    end.withLock { end in
      guard end == nil else { return }
      writes.async {
        self.write(Array("\(line)\n".utf8))
        onSent?()
      }
    }
  }

  func close() {
    finish(.closed)
  }

  private func finish(_ reason: EngineError) {
    end.withLock { end in
      guard end == nil else { return }
      end = reason
      // Wakes a blocked write. The descriptor stays open until the
      // cancel handler has run.
      shutdown(descriptor, Int32(SHUT_RDWR))
      source.cancel()
    }
  }

  private func receive(_ onLine: LineHandler, keepLine: (Int) -> Bool) {
    let (count, code, bytes) = withUnsafeTemporaryAllocation(byteCount: 65536, alignment: 1) {
      buffer in
      let count = recv(descriptor, buffer.baseAddress, buffer.count, Int32(MSG_DONTWAIT))
      return (count, errno, count > 0 ? Array(buffer[..<count]) : [])
    }
    if count < 0 {
      if code == EAGAIN || code == EINTR { return }
      return finish(code == ECONNRESET ? .disconnected : .transport(code: code))
    }
    if count == 0 { return finish(.disconnected) }
    #if canImport(Darwin)
      // Whoever wrote this is the last process that used the other end.
      knownPeer.withLock { peer in
        if peer == nil { peer = EnginePeer.token(of: descriptor) }
      }
    #endif

    let newline = UInt8(ascii: "\n")
    let pieces = bytes.split(separator: newline, omittingEmptySubsequences: false)
    do throws(EngineError) {
      for (index, piece) in pieces.enumerated() {
        guard end.withLock({ $0 == nil }) else { return }
        let complete = index < pieces.count - 1
        let line = partial.withLock { partial -> [UInt8]? in
          defer { if complete { partial = [] } }
          guard let count = partial?.count else { return nil }
          guard keepLine(count + piece.count) else {
            partial = nil
            return nil
          }
          partial?.append(contentsOf: piece)
          return complete ? partial : nil
        }
        if let line { try onLine(String(decoding: line, as: UTF8.self)) }
      }
    } catch {
      finish(error)
    }
  }

  private func write(_ bytes: [UInt8]) {
    var sent = 0
    while sent < bytes.count, end.withLock({ $0 == nil }) {
      let count = bytes.withUnsafeBytes {
        #if canImport(Darwin)
          Darwin.send(descriptor, $0.baseAddress! + sent, $0.count - sent, 0)
        #else
          Glibc.send(descriptor, $0.baseAddress! + sent, $0.count - sent, Int32(MSG_NOSIGNAL))
        #endif
      }
      if count >= 0 {
        sent += count
        continue
      }
      switch errno {
      case EINTR: continue
      // macOS is briefly out of socket buffers.
      case ENOBUFS: usleep(1000)
      // The reader reports this, after any lines that are still unread.
      case EPIPE, ECONNRESET: return
      case let code: return finish(.transport(code: code))
      }
    }
  }

  private static func closeSocket(_ descriptor: Int32) {
    #if canImport(Darwin)
      Darwin.close(descriptor)
    #else
      Glibc.close(descriptor)
    #endif
  }

  package static func connect(
    to path: String, makeSocket: (Int32, Int32, Int32) -> Int32 = socket
  ) throws(EngineError) -> Int32 {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      throw .socketPathTooLong(path)
    }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

    // Child processes must not inherit the connection, and a write after
    // the engine exits must fail instead of raising SIGPIPE.
    #if canImport(Darwin)
      let descriptor = makeSocket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else { throw .cannotConnect(path: path, code: errno) }
      var enabled: Int32 = 1
      let connected =
        fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
        && setsockopt(
          descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
        && withUnsafePointer(to: &address) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
          }
        } == 0
    #else
      let descriptor = makeSocket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
      guard descriptor >= 0 else { throw .cannotConnect(path: path, code: errno) }
      let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      } == 0
    #endif
    guard connected else {
      let code = errno
      closeSocket(descriptor)
      throw .cannotConnect(path: path, code: code)
    }
    return descriptor
  }
}
