import Foundation

public enum GuestLocationSwitch: Equatable, Sendable {
  case applied
  case unsupported
}

extension GuestClient {
  /// Turns Android's location setting on or off with `location.set`. Returns
  /// `.unsupported` if the guest image does not know the operation.
  public func setLocationEnabled(_ enabled: Bool) async throws -> GuestLocationSwitch {
    let payload = try JSONEncoder().encode(LocationRequest(enabled: enabled))
    let socket = try GuestSocket()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            try socket.connect(path: socketPath)
            var size = UInt32(payload.count).bigEndian
            try socket.write(withUnsafeBytes(of: &size) { Data($0) })
            try socket.write(payload)
            continuation.resume(returning: try Self.receiveLocationReply(socket))
          } catch {
            continuation.resume(throwing: socket.isCancelled ? CancellationError() : error)
          }
        }
      }
    } onCancel: {
      socket.cancel()
    }
  }

  private static func receiveLocationReply(_ socket: GuestSocket) throws -> GuestLocationSwitch {
    let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
    let body = try socket.read(count)
    guard let reply = try? JSONDecoder().decode(LocationReply.self, from: body), reply.v == 1 else {
      throw GuestError.invalidReply
    }
    if reply.ok { return .applied }
    if reply.error == "unknown operation" { return .unsupported }
    throw GuestError.rejected(reply.error ?? "Android declined the request.")
  }
}

private struct LocationRequest: Encodable, Sendable {
  let v = 1
  let op = "location.set"
  let enabled: Bool
}

private struct LocationReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let error: String?
}

/// Works through changes to Android's location setting, in order.
@MainActor
public enum LocationSwitcher {
  /// Reports each step. The first one that does not apply ends the run and is
  /// reported for the last step too, because that is the setting the user chose.
  public static func run(
    _ steps: [Bool],
    request: @Sendable (Bool) async throws -> GuestLocationSwitch,
    answered: (Bool, AndroidLocationSetting) -> Void
  ) async {
    for enabled in steps {
      guard !Task.isCancelled else { return }
      let answer: AndroidLocationSetting
      do {
        answer = try await request(enabled) == .applied ? .applied : .unsupported
      } catch {
        answer = .failed
      }
      guard !Task.isCancelled else { return }
      answered(enabled, answer)
      guard answer == .applied else {
        if let last = steps.last, last != enabled { answered(last, answer) }
        return
      }
    }
  }
}
