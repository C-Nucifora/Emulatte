import Foundation

public enum GuestAccessibilityError: String, Error, Sendable {
  case busy, unavailable, disabled, stale, refused, locked, revoked, unsupported, rejected
}

public enum GuestAccessibilityEvent: Sendable {
  case ready, locked, disconnected
  case snapshot(GuestAccessibilitySnapshot)
  case announce(text: String, highPriority: Bool)
}

extension GuestClient {
  /// Reads the guest identity and permission revision without enabling the service.
  public func accessibilityStatus() async throws -> GuestAccessibilityStatus {
    try await accessibilityRequest(AccessibilityRequest(op: "a11y.status")) { socket in
      let reply = try await AccessibilityReply.read(socket)
      guard let status = reply.status, case nil = reply.event else {
        throw GuestError.invalidReply
      }
      return status
    }
  }

  /// The legacy operation would enable the service even if it ignored the revision.
  public func accessibilitySession(
    revision: UUID, grant: UUID, onReady: @escaping @Sendable () async throws -> Void
  ) async throws {
    let request = AccessibilityRequest(op: "a11y.connect", revision: revision, grant: grant)
    try await accessibilityRequest(request) { socket in
      guard case .ready? = try await AccessibilityReply.read(socket).event else {
        throw GuestError.invalidReply
      }
      try await onReady()
      guard case .disconnected? = try await AccessibilityReply.read(socket).event else {
        throw GuestError.invalidReply
      }
    }
  }

  public func watchAccessibility(
    grant: UUID, display: Int,
    _ receive: @escaping @MainActor @Sendable (GuestAccessibilityEvent) -> Void
  ) async throws {
    let request = AccessibilityRequest(op: "a11y.watch", grant: grant, display: display)
    try await accessibilityRequest(request) { socket in
      try await Self.readAccessibilityEvents(
        read: { try await AccessibilityReply.read(socket).event }, receive: receive)
    }
  }

  // Await delivery on the main actor before starting another read on this watch.
  static func readAccessibilityEvents(
    read: @Sendable () async throws -> GuestAccessibilityEvent?,
    receive: @MainActor @Sendable (GuestAccessibilityEvent) -> Void
  ) async throws {
    guard case .ready? = try await read() else { throw GuestError.invalidReply }
    await receive(.ready)
    while let event = try await read() {
      if case .ready = event { throw GuestError.invalidReply }
      await receive(event)
      if case .disconnected = event { return }
    }
    throw GuestError.invalidReply
  }

  public func accessibilityAction(
    grant: UUID, display: Int, node: Int, action: GuestAccessibilityAction,
    text: String? = nil, selection: [Int]? = nil
  ) async throws {
    let request = AccessibilityRequest(
      op: "a11y.action", grant: grant, display: display, node: node, action: action, text: text,
      selection: selection)
    try await accessibilityRequest(request) { socket in
      guard case nil = try await AccessibilityReply.read(socket).event else {
        throw GuestError.invalidReply
      }
    }
  }

  private func accessibilityRequest<T: Sendable>(
    _ request: AccessibilityRequest, _ body: (GuestSocket) async throws -> T
  ) async throws -> T {
    let socket = try GuestSocket()
    return try await withTaskCancellationHandler {
      try await accessibilityIO {
        let payload = try JSONEncoder().encode(request)
        guard payload.count <= 1 << 20 else {
          throw PlayerError("The request exceeds the guest's 1 MiB limit.")
        }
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

private struct AccessibilityRequest: Encodable, Sendable {
  let v = 1
  let op: String
  var revision: UUID?
  var grant: UUID?
  var display: Int?
  var node: Int?
  var action: GuestAccessibilityAction?
  var text: String?
  var selection: [Int]?
}

private struct AccessibilityReply: Decodable, Sendable {
  let event: GuestAccessibilityEvent?
  let status: GuestAccessibilityStatus?

  private enum Key: CodingKey { case v, ok, code, error, event, text, priority, instance }

  init(from decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: Key.self)
    guard try fields.decode(Int.self, forKey: .v) == 1 else { throw GuestError.invalidReply }
    guard try fields.decode(Bool.self, forKey: .ok) else {
      if let code = try fields.decodeIfPresent(String.self, forKey: .code),
        let error = GuestAccessibilityError(rawValue: code)
      {
        throw error
      }
      // Discard all free-form errors. They may contain private screen content.
      if try fields.decodeIfPresent(String.self, forKey: .error) == "unknown operation" {
        throw GuestAccessibilityError.unsupported
      }
      throw GuestAccessibilityError.rejected
    }
    status = fields.contains(.instance) ? try? GuestAccessibilityStatus(from: decoder) : nil
    switch try fields.decodeIfPresent(String.self, forKey: .event) {
    case nil: event = nil
    case "revoked": throw GuestAccessibilityError.revoked
    case "ready": event = .ready
    case "snapshot": event = .snapshot(try GuestAccessibilitySnapshot(from: decoder))
    case "announce":
      event = .announce(
        text: try fields.decode(String.self, forKey: .text),
        highPriority: try fields.decodeIfPresent(String.self, forKey: .priority) == "high")
    case "locked": event = .locked
    case "disconnected": event = .disconnected
    default: throw GuestError.invalidReply
    }
  }

  static func read(_ socket: GuestSocket) async throws -> Self {
    try await accessibilityIO {
      let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
      guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
      let body = try socket.read(count)
      do {
        return try CheckedJSON(body, bytes: 16 << 20).decode(Self.self)
      } catch let error as GuestAccessibilityError {
        throw error
      } catch {
        throw GuestError.invalidReply
      }
    }
  }
}

/// Idle watches block in read. Keep them off the cooperative thread pool.
private func accessibilityIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws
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
