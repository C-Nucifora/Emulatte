import Darwin
import EngineClient
import Foundation
import Synchronization

/// Avo sends one acknowledgement, then reads frames until EOF. Write on the
/// capture queue itself so AVFoundation drops late frames under back pressure.
final class CameraSocket: Sendable {
  private struct State {
    var connection: OwnedDescriptor?
    /// Set only after the engine has accepted this feed.
    var route: EngineRoute?
    var cancelled = false
  }
  private let state = Mutex(State())

  var cancelled: Bool { state.withLock { $0.cancelled } }

  func cancel() {
    state.withLock { state in
      state.cancelled = true
      state.route = nil
      guard let descriptor = state.connection?.descriptor else { return }
      if shutdown(descriptor, SHUT_RDWR) == -1 && errno == ENOTCONN {
        _ = shutdown(descriptor, SHUT_WR)
      }
    }
  }

  /// `cancel` can't reach the connect itself, and doesn't have to. In XNU,
  /// `unp_connect` in bsd/kern/uipc_usrreq.c never waits for `accept`. With a full
  /// queue, `sonewconn` in uipc_socket2.c gives it no socket, and it fails at once.
  /// The first write looks for a cancel that came during it.
  func connect(_ route: EngineRoute) -> Bool {
    state.withLock { state in
      state.connection = nil
      state.route = nil
    }
    guard !cancelled, let connection = try? route.open(.control) else { return false }
    let descriptor = connection.descriptor
    let next = OwnedDescriptor(descriptor)
    // Drop a socket that arrived after cancel shut down the previous one.
    state.withLock { state in
      if !state.cancelled { state.connection = next }
    }
    guard writeAll(EngineCommand.cameraFeed) else { return false }
    for expected in "ok\n".utf8 {
      var byte: UInt8 = 0
      var count: Int
      repeat {
        count = recv(descriptor, &byte, 1, 0)
      } while count < 0 && errno == EINTR
      guard count == 1, byte == expected else { return false }
    }
    return state.withLock { state in
      guard !state.cancelled else { return false }
      state.route = route
      return true
    }
  }

  func write(_ data: Data) -> Bool {
    guard let route = state.withLock({ $0.route }) else { return false }
    if writeAll(data) { return true }
    // The feed can close while the event subscription stays up. Start the
    // whole packet again on a fresh feed, once. A pause cancels both writes.
    guard connect(route) else { return false }
    return writeAll(data)
  }

  private func writeAll(_ data: Data) -> Bool {
    guard let descriptor = state.withLock({ $0.connection?.descriptor }) else { return false }
    return data.withUnsafeBytes { bytes in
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
