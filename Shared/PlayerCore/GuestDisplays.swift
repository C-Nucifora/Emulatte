import EngineClient
import Foundation

extension GuestClient {
  /// Throws what a window with a connection of its own is refused with, unlike
  /// `displays`, so that the reason is not lost.
  package func displayStates() async throws -> [GuestDisplayState] {
    try await displayRequest(DisplayRequest(op: "displays"), timeout: replyTimeout) { socket in
      try await DisplayReply.read(socket).states()
    }
  }

  package func watchDisplays(
    onFailure: @escaping @Sendable (GuestError) async -> Void,
    _ receive: @escaping @Sendable ([GuestDisplayState]) async -> Void
  ) async throws {
    try await displayRequest(DisplayRequest(op: "displays.watch")) { socket in
      while true {
        do {
          let reply = try await DisplayReply.read(socket, watching: true)
          guard reply.event == "displays" else { throw GuestError.invalidReply }
          let states = try reply.states()
          guard states.allSatisfy(\.supportsChanges) else { throw GuestError.invalidReply }
          await receive(states)
        } catch GuestError.replyTooLarge {
          await onFailure(.replyTooLarge)
        } catch GuestError.invalidReply {
          await onFailure(.invalidReply)
        }
      }
    }
  }

  package func setDensity(_ density: Int, for display: GuestDisplayState) async throws {
    let request = DisplayRequest(
      op: "display.density", display: display.id, port: display.port, density: density)
    try await displayRequest(request, timeout: replyTimeout) { socket in
      _ = try await DisplayReply.read(socket)
    }
  }

  private func displayRequest<T: Sendable>(
    _ request: DisplayRequest, timeout: Duration? = nil,
    _ body: (GuestSocket) async throws -> T
  ) async throws -> T {
    let socket = GuestSocket()
    let deadline = socket.expire(after: timeout)
    defer { deadline?.cancel() }
    return try await withTaskCancellationHandler {
      try await displayIO {
        let data = try JSONEncoder().encode(request)
        try socket.connect(route)
        var size = UInt32(data.count).bigEndian
        try socket.write(withUnsafeBytes(of: &size) { Data($0) })
        try socket.write(data)
      }
      return try await body(socket)
    } onCancel: {
      socket.cancel()
    }
  }
}

private struct DisplayRequest: Encodable, Sendable {
  let v = 1
  let op: String
  var display: Int?
  var port: Int?
  var density: Int?
}

private struct DisplayReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let error: String?
  let event: String?
  let displays: [GuestDisplayState]?

  static func read(_ socket: GuestSocket, watching: Bool = false) async throws -> Self {
    try await displayIO {
      let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
      guard count > 0 else { throw GuestError.invalidReply }
      guard count <= 16 << 20 else {
        // Only the watch needs the next frame on this connection.
        if watching {
          var left = count
          while left > 0 {
            left -= try socket.read(min(left, 64 << 10)).count
          }
        }
        throw GuestError.replyTooLarge
      }
      let body = try socket.read(count)
      let document = try GuestClient.checkReply(body, operation: "displays")
      guard let reply = try? document.decode(Self.self), reply.v == 1 else {
        throw GuestError.invalidReply
      }
      guard reply.ok else {
        throw GuestError.rejected(reply.error ?? "Android declined the display request.")
      }
      return reply
    }
  }

  func states() throws -> [GuestDisplayState] {
    guard let displays else { throw GuestError.invalidReply }
    return displays
  }
}

private func displayIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
  try Task.checkCancellation()
  let result = await withCheckedContinuation { continuation in
    DispatchQueue.global(qos: .userInitiated).async {
      continuation.resume(returning: Result { try work() })
    }
  }
  try Task.checkCancellation()
  return try result.get()
}

extension PanelChanges {
  /// The changes of this process, in turn with those of every launcher and the manager.
  public init(
    guest: GuestClient, onMove: @escaping @Sendable () -> Void = {},
    send: @escaping @Sendable (EngineCommand) async throws -> Void
  ) {
    var asking = guest
    // An answer that takes longer must not keep the turn from the others.
    asking.replyTimeout = Self.settles
    self.init(
      listed: { [asking] in
        Dictionary(
          try await asking.displays().map { ($0.port, Size(width: $0.width, height: $0.height)) },
          uniquingKeysWith: { first, _ in first })
      }, send: send, enter: { DisplayLease.turn() }, stayAwake: { Awake() },
      onMove: onMove)
  }
}

/// Keeps App Nap away from this process, which macOS would otherwise slow down behind
/// other windows. The Mac itself may still sleep.
private final class Awake: Sendable {
  // Only handed back, never used.
  private nonisolated(unsafe) let activity = ProcessInfo.processInfo.beginActivity(
    options: .userInitiatedAllowingIdleSystemSleep, reason: "Changing an Android display")

  deinit { ProcessInfo.processInfo.endActivity(activity) }
}
