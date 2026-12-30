import EngineClient
import Foundation

/// Both clipboard.watch and content.offer can be absent on older guests.
enum SharingError: Error {
  case unknownOperation
  case busy
}

extension GuestClient {
  /// True for a rejected local clip or a fully written request. If the
  /// reply is lost, sending the same change again could overwrite a newer one.
  @MainActor
  package func forwardClipboardText(
    _ text: String, isCurrent: @MainActor @Sendable () -> Bool
  ) async -> Bool {
    guard !text.isEmpty else { return true }
    do {
      try await writeClipboard(text, validate: {
        guard isCurrent() else { throw CancellationError() }
      }) { socket in
        _ = try? Self.checkReply(SharingReply.frame(socket), operation: "clipboard.set")
      }
      return true
    } catch is PlayerError, is EncodingError {
      return true  // The local clip could not be encoded for Android.
    } catch {
      return false
    }
  }

  // The Edit command and automatic sync get separate clients for the same
  // engine. Reserve the turn before either can start connecting.
  private struct ClipboardWaiter {
    let id: UUID
    let ready: CheckedContinuation<Void, any Error>
  }
  @MainActor private static var clipboardWaiters: [EngineRoute: [ClipboardWaiter]] = [:]

  @MainActor
  func writeClipboard(
    _ text: String, validate: @MainActor () throws -> Void,
    reply: @escaping @Sendable (GuestSocket) throws -> Void
  ) async throws {
    let queued = Self.clipboardWaiters[route] != nil
    if queued {
      let id = UUID()
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { ready in
          Self.clipboardWaiters[route, default: []].append(ClipboardWaiter(id: id, ready: ready))
        }
      } onCancel: {
        Task { @MainActor in
          guard let index = Self.clipboardWaiters[route]?.firstIndex(where: { $0.id == id }) else {
            return  // Already handed the turn. The new owner checks for cancellation below.
          }
          Self.clipboardWaiters[route]?.remove(at: index).ready.resume(throwing: CancellationError())
        }
      }
    } else {
      Self.clipboardWaiters[route] = []
    }
    defer {
      if Self.clipboardWaiters[route]?.isEmpty == true {
        Self.clipboardWaiters[route] = nil
      } else {
        Self.clipboardWaiters[route]?.removeFirst().ready.resume()
      }
    }
    try Task.checkCancellation()
    if queued { try validate() }
    try await sendClipboard(text, validate: validate, reply: reply)
  }

  private func sendClipboard(
    _ text: String, validate: @MainActor () throws -> Void,
    reply: @escaping @Sendable (GuestSocket) throws -> Void
  ) async throws {
    let data = try sharingData(
      Request(op: "clipboard.set", text: text), formatting: .withoutEscapingSlashes)
    let socket = GuestSocket()
    let deadline = socket.expire(after: replyTimeout)
    defer { deadline?.cancel() }
    try await withTaskCancellationHandler {
      try await sharingIO { try socket.connect(route) }
    } onCancel: {
      socket.cancel()
    }
    try await validate()
    // Once we start writing, let Android answer before another write can
    // overtake this one. The socket deadline still ends a stalled exchange.
    try await sharingIO(keepResultOnCancellation: true) {
      try writeSharingFrame(data, to: socket)
      try reply(socket)
    }
  }

  func withSharingRequest<Request: Encodable & Sendable>(
    _ request: Request, timeout: Duration? = nil,
    body: @Sendable (GuestSocket) async throws -> Void
  ) async throws {
    let socket = GuestSocket()
    let deadline = socket.expire(after: timeout)
    defer { deadline?.cancel() }
    try await withTaskCancellationHandler {
      defer { socket.cancel() }
      try await sharingIO {
        let data = try sharingData(request)
        try socket.connect(route)
        try writeSharingFrame(data, to: socket)
      }
      try await body(socket)
    } onCancel: {
      socket.cancel()
    }
  }
}

private func sharingData(
  _ request: some Encodable, formatting: JSONEncoder.OutputFormatting = []
) throws -> Data {
  let encoder = JSONEncoder()
  encoder.outputFormatting = formatting
  let data = try encoder.encode(request)
  guard data.count <= 1 << 20 else {
    throw PlayerError("The request exceeds the guest's 1 MiB limit.")
  }
  return data
}

private func writeSharingFrame(_ data: Data, to socket: GuestSocket) throws {
  var size = UInt32(data.count).bigEndian
  try socket.write(withUnsafeBytes(of: &size) { Data($0) })
  try socket.write(data)
}

struct SharingReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let code: String?
  let error: String?
  let event: String?
  let seq: Int?
  let text: String?

  fileprivate static func frame(_ socket: GuestSocket) throws -> Data {
    let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
    return try socket.read(count)
  }

  static func read(_ socket: GuestSocket) async throws -> Self {
    try await sharingIO {
      let body = try frame(socket)
      guard !body.contains(0), String(validating: body, as: UTF8.self) != nil,
        let reply = try? CheckedJSON(body, bytes: 16 << 20).decode(Self.self), reply.v == 1
      else { throw GuestError.invalidReply }
      guard reply.ok else {
        switch reply.code {
        case "busy": throw SharingError.busy
        case "locked": throw GuestError.locked
        case "unsupported": throw GuestOfferError.unsupported
        default:
          if reply.error?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == "unknown operation"
          {
            throw SharingError.unknownOperation
          }
          throw GuestError.rejected(reply.error ?? "Android declined the request.")
        }
      }
      return reply
    }
  }
}

private func sharingIO<T: Sendable>(
  keepResultOnCancellation: Bool = false, _ work: @escaping @Sendable () throws -> T
) async throws -> T {
  try Task.checkCancellation()
  let result = await withCheckedContinuation { continuation in
    DispatchQueue.global(qos: .userInitiated).async {
      continuation.resume(returning: Result { try work() })
    }
  }
  if !keepResultOnCancellation { try Task.checkCancellation() }
  return try result.get()
}
