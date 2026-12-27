import Darwin
import EngineClient
import Foundation
import Synchronization

/// One Firecracker-style connection to an Android vsock port. Only the worker
/// thread does I/O. Cancellation and the time limit can interrupt a pending read
/// or a blocked send.
final class GuestSocket: Sendable {
  private enum End { case cancelled, expired }
  private struct State {
    /// Nil until connected. Closed only when the last user of this object is gone.
    var descriptor: Int32?
    /// A connection that the manager or the engine has yet to hand over.
    var opening: Pending<OwnedDescriptor>?
    var end: End?
  }
  private let state = Mutex(State())

  deinit {
    if let descriptor = state.withLock({ $0.descriptor }) { Darwin.close(descriptor) }
  }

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
    state.withLock { state in
      state.end = state.end ?? reason
      state.opening?.cancel()
      guard let descriptor = state.descriptor else { return }
      // Darwin can report ENOTCONN after the peer closes its write half.
      // Shut down our writer separately to interrupt a blocked upload.
      if shutdown(descriptor, SHUT_RDWR) == -1 && errno == ENOTCONN {
        _ = shutdown(descriptor, SHUT_WR)
      }
    }
  }

  /// `cancel` and the time limit also end the wait for somebody else's answer.
  ///
  /// A connect by name has nothing to interrupt. In XNU, `unp_connect` in
  /// bsd/kern/uipc_usrreq.c marks both ends as connected without waiting for
  /// `accept`. If the listener's queue is full, `sonewconn` in uipc_socket2.c gives
  /// it no socket, and the connect fails at once with ECONNREFUSED.
  private func open(_ route: EngineRoute) throws(EngineError) -> Int32 {
    guard case .passed(let source) = route else { return try route.open(.guest).descriptor }
    let opening = source.begin(.guest)
    let isOver = state.withLock { state in
      state.opening = opening
      return state.end != nil
    }
    if isOver { opening.cancel() }
    defer { state.withLock { $0.opening = nil } }
    guard let descriptor = try opening.wait().take() else { throw .closed }
    return descriptor
  }

  func connect(path: String) throws { try connect(.socket(path)) }

  func connect(_ route: EngineRoute) throws {
    try checkCancellation()
    let descriptor: Int32
    do throws(EngineError) {
      descriptor = try open(route)
    } catch {
      try checkCancellation()
      throw GuestError.connecting(error)
    }
    state.withLock { $0.descriptor = descriptor }
    // The end may have come before there was anything to shut down.
    try checkCancellation()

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

  private func connected() throws -> Int32 {
    guard let descriptor = state.withLock({ $0.descriptor }) else {
      throw GuestError.transport(ENOTCONN)
    }
    return descriptor
  }

  func write(_ data: Data) throws {
    let descriptor = try connected()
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
    let descriptor = try connected()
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

  var isCancelled: Bool { state.withLock { $0.end == .cancelled } }

  var replyAvailable: Bool {
    guard let descriptor = try? connected() else { return false }
    var byte: UInt8 = 0
    return recv(descriptor, &byte, 1, MSG_DONTWAIT | MSG_PEEK) > 0
  }

  private func checkCancellation() throws {
    switch state.withLock({ $0.end }) {
    case .cancelled: throw CancellationError()
    case .expired: throw GuestError.transport(ETIMEDOUT)
    case nil: return
    }
  }
}

extension GuestError {
  /// While Android starts, callers tell these codes from real failures.
  fileprivate static func connecting(_ error: EngineError) -> any Error {
    switch error {
    case .cannotConnect(_, let code), .transport(let code): Self.transport(code)
    case .disconnected, .closed: Self.transport(ECONNRESET)
    default: error
    }
  }
}
