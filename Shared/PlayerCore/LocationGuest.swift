import Foundation

public enum GuestLocationSwitch: Equatable, Sendable {
  case applied
  case unsupported
}

extension GuestClient {
  /// Turns Android's location setting on or off with `location.set`. Returns
  /// `.unsupported` if the guest image does not know the operation.
  public func setLocationEnabled(
    // The 10 s is a guess.
    _ enabled: Bool, timeout: Duration = .seconds(10)
  ) async throws -> GuestLocationSwitch {
    try await withThrowingTaskGroup(of: GuestLocationSwitch.self) { group in
      group.addTask { try await requestLocation(enabled) }
      group.addTask {
        try await Task.sleep(for: timeout)
        throw GuestError.unavailable
      }
      defer { group.cancelAll() }
      guard let result = try await group.next() else { throw CancellationError() }
      return result
    }
  }

  private func requestLocation(_ enabled: Bool) async throws -> GuestLocationSwitch {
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
    guard let reply = try? CheckedJSON(body, bytes: 16 << 20).decode(LocationReply.self), reply.v == 1 else {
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
  /// Reports each answer. A lost reply is tried again until the task is
  /// cancelled. A refusal ends the run. Any failure is reported for the last
  /// step too, because that is the setting the user chose.
  public static func run(
    _ steps: [Bool],
    request: @Sendable (Bool) async throws -> GuestLocationSwitch,
    wait: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    answered: (Bool, AndroidLocationSetting) -> Void
  ) async {
    for enabled in steps {
      var failures = 0
      while true {
        guard !Task.isCancelled else { return }
        let answer: AndroidLocationSetting
        var refused = false
        do {
          answer = try await request(enabled) == .applied ? .applied : .unsupported
        } catch {
          answer = .failed
          if case GuestError.rejected = error { refused = true }
        }
        guard !Task.isCancelled else { return }
        answered(enabled, answer)
        if answer == .applied { break }
        if let last = steps.last, last != enabled { answered(last, answer) }
        guard answer == .failed, !refused else { return }
        failures += 1
        do {
          try await wait(GuestClockSession.retryDelay(afterFailures: failures))
        } catch { return }
      }
    }
  }
}
