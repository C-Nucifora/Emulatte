import Darwin
import EngineClient
import Foundation
import Synchronization

/// One Firecracker-style connection to an Android vsock port. Only the worker
/// thread does I/O. Cancellation and the time limit can interrupt a pending read
/// or a blocked send.
final class GuestSocket: Sendable {
  private let descriptor: Int32
  private enum End { case cancelled, expired }
  private let end = Mutex<End?>(nil)

  init() throws {
    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw GuestError.transport(errno) }
    var enabled: Int32 = 1
    guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(
        descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
        socklen_t(MemoryLayout.size(ofValue: enabled))) == 0
    else {
      let code = errno
      Darwin.close(descriptor)
      throw GuestError.transport(code)
    }
    self.descriptor = descriptor
  }

  deinit { Darwin.close(descriptor) }

  func cancel() { finish(.cancelled) }

  /// Closes the connection after this long. Cancel the result once the exchange is
  /// over. Pass nil where Android waits for a person, or for the next event.
  func expire(after timeout: Duration?) -> Task<Void, any Error>? {
    timeout.map { timeout in
      Task { [weak self] in
        // Time the Mac spends asleep doesn't count.
        try await Task.sleep(for: timeout, clock: .suspending)
        self?.finish(.expired)
      }
    }
  }

  private func finish(_ reason: End) {
    end.withLock { $0 = $0 ?? reason }
    // Darwin can report ENOTCONN after the peer closes its write half.
    // Shut down our writer separately to interrupt a blocked upload.
    if shutdown(descriptor, SHUT_RDWR) == -1 && errno == ENOTCONN {
      _ = shutdown(descriptor, SHUT_WR)
    }
  }

  func connect(path: String) throws {
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path), !bytes.contains(0)
    else { throw PlayerError("macOS requires a socket path of at most 103 bytes.") }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    try checkCancellation()
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0 else {
      let code = errno
      try checkCancellation()
      throw GuestError.transport(code)
    }
    guard EnginePeer.accepts(descriptor) else { throw EngineError.untrustedPeer }

    try write(Data("CONNECT 5701\n".utf8))
    var line = Data()
    // "OK " followed by a decimal UInt32 and a newline.
    while line.count <= 13 {
      let byte = try read(1)[0]
      if byte == 10 {
        let response = String(decoding: line, as: UTF8.self)
        guard response.hasPrefix("OK "), UInt32(response.dropFirst(3)) != nil else {
          throw GuestError.unavailable
        }
        return
      }
      line.append(byte)
    }
    throw GuestError.unavailable
  }

  func write(_ data: Data) throws {
    try data.withUnsafeBytes { bytes in
      var sent = 0
      while sent < bytes.count {
        try checkCancellation()
        let count = send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
        if count < 0, errno == EINTR { continue }
        if count <= 0 {
          let code = count == 0 ? EPIPE : errno
          try checkCancellation()
          throw GuestError.transport(code)
        }
        sent += count
      }
    }
  }

  func read(_ size: Int) throws -> Data {
    var data = Data(count: size)
    try data.withUnsafeMutableBytes { bytes in
      var received = 0
      while received < bytes.count {
        try checkCancellation()
        let count = recv(descriptor, bytes.baseAddress! + received, bytes.count - received, 0)
        if count < 0, errno == EINTR { continue }
        if count <= 0 {
          let code = count == 0 ? ECONNRESET : errno
          try checkCancellation()
          throw GuestError.transport(code)
        }
        received += count
      }
    }
    return data
  }

  var isCancelled: Bool { end.withLock { $0 == .cancelled } }

  var replyAvailable: Bool {
    var byte: UInt8 = 0
    return recv(descriptor, &byte, 1, MSG_DONTWAIT | MSG_PEEK) > 0
  }

  private func checkCancellation() throws {
    switch end.withLock({ $0 }) {
    case .cancelled: throw CancellationError()
    case .expired: throw GuestError.transport(ETIMEDOUT)
    case nil: return
    }
  }
}
