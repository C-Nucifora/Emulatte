import Foundation

/// The last two fields are absent on guests that predate display watches.
package struct GuestDisplayState: Decodable, Sendable, Equatable {
  package let id: Int
  package let port: Int
  package let width: Int
  package let height: Int
  package let rotation: Int?
  package let density: Int?

  package var supportsChanges: Bool { rotation != nil && density != nil }
}

extension GuestClient {
  package func displayStates() async throws -> [GuestDisplayState] {
    try await displayRequest(DisplayRequest(op: "displays"), timeout: replyTimeout) { socket in
      try await DisplayReply.read(socket).states()
    }
  }

  package func watchDisplays(
    _ receive: @escaping @Sendable ([GuestDisplayState]) async -> Void
  ) async throws {
    try await displayRequest(DisplayRequest(op: "displays.watch")) { socket in
      while true {
        let reply = try await DisplayReply.read(socket)
        guard reply.event == "displays" else { throw GuestError.invalidReply }
        let states = try reply.states()
        guard states.allSatisfy(\.supportsChanges) else { throw GuestError.invalidReply }
        await receive(states)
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
    let socket = try GuestSocket()
    let deadline = socket.expire(after: timeout)
    defer { deadline?.cancel() }
    return try await withTaskCancellationHandler {
      try await displayIO {
        let data = try JSONEncoder().encode(request)
        try socket.connect(path: socketPath)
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

  static func read(_ socket: GuestSocket) async throws -> Self {
    try await displayIO {
      let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
      guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
      let body = try socket.read(count)
      guard let reply = try? JSONDecoder().decode(Self.self, from: body), reply.v == 1 else {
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
