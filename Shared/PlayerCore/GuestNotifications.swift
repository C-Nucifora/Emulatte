import Foundation

public enum GuestNotification: Sendable {
  case ready
  case posted(id: String, package: String, label: String, title: String, text: String)
  case removed(id: String)
  case disconnected
}

extension GuestClient {
  public func notificationAccess(request: Bool) async throws -> Bool {
    let op = request ? "notifications.request" : "notifications.status"
    return try await withNotificationSocket(op) { socket in
      guard let allowed = try await NotificationReply.read(from: socket).allowed else {
        throw GuestError.invalidReply
      }
      return allowed
    }
  }

  /// Waits for the receiver before reading the next frame. The watch ends
  /// after the receiver handles `.disconnected`.
  public func watchNotifications(
    _ receive: @escaping @Sendable (GuestNotification) async -> Void
  ) async throws {
    try await withNotificationSocket("notifications.watch") { socket in
      while true {
        let event = try await NotificationReply.read(from: socket).notification()
        await receive(event)
        if case .disconnected = event { return }
      }
    }
  }

  private func withNotificationSocket<T: Sendable>(
    _ op: String, _ body: (GuestSocket) async throws -> T
  ) async throws -> T {
    let socket = try GuestSocket()
    return try await withTaskCancellationHandler {
      try await notificationIO {
        let payload = try JSONEncoder().encode(NotificationRequest(op: op))
        try socket.connect(path: socketPath)
        var size = UInt32(payload.count).bigEndian
        try socket.write(withUnsafeBytes(of: &size) { Data($0) })
        try socket.write(payload)
      }
      return try await body(socket)
    } onCancel: {
      socket.cancel()
    }
  }
}

private struct NotificationRequest: Encodable {
  let v = 1
  let op: String
}

private struct NotificationReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let allowed: Bool?
  let event: String?
  let id: String?
  let package: String?
  let label: String?
  let title: String?
  let text: String?

  static func read(from socket: GuestSocket) async throws -> NotificationReply {
    try await notificationIO {
      let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
      guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
      let body = try socket.read(count)
      guard let reply = try? JSONDecoder().decode(NotificationReply.self, from: body), reply.v == 1
      else {
        throw GuestError.invalidReply
      }
      // Guest error strings may contain notification content.
      guard reply.ok else {
        throw GuestError.rejected("Android declined the notification request.")
      }
      return reply
    }
  }

  func notification() throws -> GuestNotification {
    if event == "ready" { return .ready }
    if event == "disconnected" { return .disconnected }
    guard let id, UUID(uuidString: id) != nil else { throw GuestError.invalidReply }
    if event == "removed" { return .removed(id: id) }
    guard event == "posted", let package, let label, let title, let text else {
      throw GuestError.invalidReply
    }
    return .posted(id: id, package: package, label: label, title: title, text: text)
  }
}

/// Keep blocking socket work off the cooperative pool. Cancellation can make
/// a blocked read fail with a transport error, so check it before unwrapping.
private func notificationIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws
  -> T
{
  try Task.checkCancellation()
  let result = await withCheckedContinuation { continuation in
    DispatchQueue.global(qos: .userInitiated).async {
      continuation.resume(returning: Result { try work() })
    }
  }
  try Task.checkCancellation()
  return try result.get()
}
