import Darwin
import EngineClient
import Foundation
import Synchronization

/// Avo sends one acknowledgement, then reads frames until EOF. Write on the
/// capture queue itself so AVFoundation drops late frames under back pressure.
final class CameraSocket: Sendable {
  private let descriptor: Int32
  private let closed = Mutex(false)

  init?() {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var enabled: Int32 = 1
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
    else {
      Darwin.close(fd)
      return nil
    }
    descriptor = fd
  }

  deinit { Darwin.close(descriptor) }

  var cancelled: Bool { closed.withLock { $0 } }

  func cancel() {
    closed.withLock { $0 = true }
    if shutdown(descriptor, SHUT_RDWR) == -1 && errno == ENOTCONN {
      _ = shutdown(descriptor, SHUT_WR)
    }
  }

  func connect(path: String) -> Bool {
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    guard !cancelled, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard result == 0, EnginePeer.accepts(descriptor), write(EngineCommand.cameraFeed) else { return false }
    for expected in "ok\n".utf8 {
      var byte: UInt8 = 0
      var count: Int
      repeat {
        count = recv(descriptor, &byte, 1, 0)
      } while count < 0 && errno == EINTR
      guard count == 1, byte == expected else { return false }
    }
    return !cancelled
  }

  func write(_ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
      var sent = 0
      while sent < bytes.count {
        guard !cancelled else { return false }
        let count = send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { return false }
        sent += count
      }
      return true
    }
  }
}
