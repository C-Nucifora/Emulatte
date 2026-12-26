import Foundation

public enum GuestClockSync: Equatable, Sendable {
  case synced
  case unsupported
}

extension GuestClient {
  /// Sends the Mac's wall clock and optional Olson time zone ID to Android.
  /// Returns `.unsupported` if an older guest image does not know `clock.set`.
  public func setClock(_ date: Date = .now, timeZone: TimeZone? = .autoupdatingCurrent)
    async throws -> GuestClockSync
  {
    let millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
    return try await setClock(millis: millis, timeZone: timeZone?.identifier)
  }

  public func setClock(millis: Int64, timeZone: String? = nil) async throws -> GuestClockSync {
    let zone = timeZone.flatMap { $0.isEmpty ? nil : $0 }
    let payload = try JSONEncoder().encode(ClockRequest(millis: millis, timezone: zone))
    let socket = try GuestSocket()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            try socket.connect(path: socketPath)
            var size = UInt32(payload.count).bigEndian
            try socket.write(withUnsafeBytes(of: &size) { Data($0) })
            try socket.write(payload)
            continuation.resume(returning: try Self.receiveClockReply(socket))
          } catch {
            continuation.resume(throwing: socket.isCancelled ? CancellationError() : error)
          }
        }
      }
    } onCancel: {
      socket.cancel()
    }
  }

  private static func receiveClockReply(_ socket: GuestSocket) throws -> GuestClockSync {
    let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
    let body = try socket.read(count)
    guard let reply = try? CheckedJSON(body, bytes: 16 << 20).decode(ClockReply.self), reply.v == 1 else {
      throw GuestError.invalidReply
    }
    if reply.ok { return .synced }
    let reason = reply.error?.trimmingCharacters(in: .whitespacesAndNewlines)
    if reason?.lowercased() == "unknown operation" { return .unsupported }
    throw GuestError.rejected(reply.error ?? "Android declined the request.")
  }
}

/// Tracks `clock.set` support for one Android session so an older guest is
/// queried at most once and background sync errors stay out of the UI.
public actor GuestClockSession {
  private let guest: GuestClient
  public private(set) var isSupported = true

  public init(guest: GuestClient) {
    self.guest = guest
  }

  /// The longest wait between attempts. One small request a minute costs little,
  /// and a guest that recovers late still gets the right time within a minute.
  public static let longestRetryDelay = Duration.seconds(60)

  /// How long to wait after this many failures in a row. The first wait is one
  /// second, and each wait doubles up to `longestRetryDelay`.
  public static func retryDelay(afterFailures failures: Int) -> Duration {
    min(.seconds(1 << min(max(failures - 1, 0), 6)), longestRetryDelay)
  }

  public func sync(
    // The request carries the time, so a late one sets a stale clock. The 5 s is a guess.
    date: Date = .now, timeZone: TimeZone? = .autoupdatingCurrent,
    timeout: Duration = .seconds(5)
  ) async -> GuestClockSync? {
    let millis = Int64((date.timeIntervalSince1970 * 1000).rounded())
    return await sync(millis: millis, timeZone: timeZone?.identifier, timeout: timeout)
  }

  public func sync(
    millis: Int64, timeZone: String? = nil, timeout: Duration = .seconds(5)
  ) async -> GuestClockSync? {
    guard isSupported else { return .unsupported }
    do {
      let result = try await runWithTimeout(timeout) { [guest] in
        try await guest.setClock(millis: millis, timeZone: timeZone)
      }
      if result == .unsupported { isSupported = false }
      return result
    } catch GuestError.rejected(let reason)
      where timeZone != nil && reason.lowercased().hasPrefix("timezone ")
    {
      // Retry without the time zone so a non-Olson Mac zone still syncs wall time.
      do {
        let result = try await runWithTimeout(timeout) { [guest] in
          try await guest.setClock(millis: millis, timeZone: nil)
        }
        if result == .unsupported { isSupported = false }
        return result
      } catch {
        return nil
      }
    } catch {
      return nil
    }
  }

  private func runWithTimeout<T: Sendable>(
    _ timeout: Duration, work: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask { try await work() }
      group.addTask {
        try await Task.sleep(for: timeout)
        throw GuestError.unavailable
      }
      defer { group.cancelAll() }
      guard let result = try await group.next() else { throw CancellationError() }
      return result
    }
  }
}

private struct ClockRequest: Encodable, Sendable {
  let v = 1
  let op = "clock.set"
  let millis: Int64
  let timezone: String?
}

private struct ClockReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let error: String?
}
