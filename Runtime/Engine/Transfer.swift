#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Why a whole message didn't cross in time.
public enum TransferError: Error, Equatable {
  case timedOut
  case failed(Int32)
}

extension OwnedDescriptor {
  /// Reads until the other side closes, but no more than one byte past `limit`,
  /// so the caller can tell that there was more.
  public func readToEnd(limit: Int, within time: Duration) throws(TransferError) -> [UInt8] {
    let deadline = SuspendingClock.now + time
    setNonBlocking()
    var bytes: [UInt8] = []
    var part = [UInt8](repeating: 0, count: 1 << 16)
    while bytes.count <= limit {
      let count = read(descriptor, &part, min(part.count, limit + 1 - bytes.count))
      if count == 0 { return bytes }
      if count > 0 { bytes += part[..<count] } else { try waitUntilReady(POLLIN, errno, deadline) }
    }
    return bytes
  }

  public func write(_ bytes: [UInt8], within time: Duration) throws(TransferError) {
    let deadline = SuspendingClock.now + time
    setNonBlocking()
    var sent = 0
    while sent < bytes.count {
      let count = bytes[sent...].withUnsafeBytes {
        #if canImport(Darwin)
          Darwin.send(descriptor, $0.baseAddress, $0.count, 0)
        #else
          Glibc.send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL))
        #endif
      }
      if count >= 0 { sent += count } else { try waitUntilReady(POLLOUT, errno, deadline) }
    }
  }

  func setNonBlocking() {
    _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
  }

  private func waitUntilReady(
    _ events: some BinaryInteger, _ code: Int32, _ deadline: SuspendingClock.Instant
  ) throws(TransferError) {
    guard [EAGAIN, EWOULDBLOCK, EINTR, ENOBUFS].contains(code) else { throw .failed(code) }
    let left = (deadline - SuspendingClock.now) / .milliseconds(1)
    guard left > 0 else { throw .timedOut }
    var entry = pollfd(fd: descriptor, events: Int16(events), revents: 0)
    _ = poll(&entry, 1, Int32(min(left.rounded(.up), 1000)))
  }
}
