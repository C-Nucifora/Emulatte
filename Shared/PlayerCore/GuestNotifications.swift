import Foundation

public enum GuestNotification: Sendable {
  case ready
  case posted(id: String, package: String, label: String, title: String, text: String)
  case removed(id: String)
  case disconnected
}

/// Keeps one Android app from filling Notification Center. Decides only. The caller shows alerts.
public struct AlertGate {
  private struct Allowance {
    var alerts = Double(GuestLimits.alertBurst)
    var updated: ContinuousClock.Instant
  }

  private var live: [String: String] = [:]
  private var allowances: [String: Allowance] = [:]

  public init() {}

  /// The app's icon is Emulatte's, so the title has to say that Android sent this. It goes first
  /// because macOS cuts long titles at the end.
  public static func title(label: String, package: String) -> String {
    "Android: \(label.isEmpty ? package : label)"
  }

  /// False if the app, or Android as a whole, already shows as many alerts as it may. An update
  /// to a live alert always passes.
  public mutating func admit(_ id: String, package: String) -> Bool {
    if live[id] != nil { return true }
    guard live.count < GuestLimits.alerts,
      live.values.count(where: { $0 == package }) < GuestLimits.alertsPerApp
    else { return false }
    live[id] = package
    return true
  }

  public mutating func remove(_ id: String) { live[id] = nil }

  /// Past alerts still count towards the rate, so reconnecting does not reset it.
  public mutating func removeAll() { live.removeAll() }

  /// Zero if the app may show an alert now, which uses up one. Otherwise the time to wait before
  /// asking again. A waiting alert is not lost and can still be updated or removed.
  public mutating func delay(package: String, now: ContinuousClock.Instant = .now) -> Duration {
    var allowance = allowances[package] ?? Allowance(updated: now)
    allowance.alerts = min(
      Double(GuestLimits.alertBurst),
      allowance.alerts + (now - allowance.updated) / .seconds(1) * GuestLimits.alertsPerSecond)
    allowance.updated = now
    defer { allowances[package] = allowance }
    guard allowance.alerts < 1 else {
      allowance.alerts -= 1
      return .zero
    }
    return .seconds((1 - allowance.alerts) / GuestLimits.alertsPerSecond)
  }
}

/// What the person did with alerts whose notifications Android still has. Decides only.
public struct AlertResponses {
  /// Making a launcher and starting its app takes seconds. A click older than this is forgotten, so
  /// opening the app later for another reason cannot act on it.
  static let clickLifetime = Duration.seconds(60)

  private struct Click {
    let app: GuestApp
    let made: ContinuousClock.Instant

    func waits(_ now: ContinuousClock.Instant) -> Bool { now - made < AlertResponses.clickLifetime }
  }

  private var clicks: [String: Click] = [:]
  private var cleared: Set<String> = []

  public init() {}

  /// False while an earlier click on the alert still waits for its app's window.
  public mutating func click(
    _ id: String, app: GuestApp, now: ContinuousClock.Instant = .now
  ) -> Bool {
    if let click = clicks[id], click.waits(now) { return false }
    clicks[id] = Click(app: app, made: now)
    return true
  }

  /// The alerts to open now that this app has a window. Each click counts once.
  public mutating func windowReady(
    for app: String, now: ContinuousClock.Instant = .now
  ) -> [(id: String, app: GuestApp)] {
    let found = clicks.filter { $0.value.app.id == app }
    for id in found.keys { clicks[id] = nil }
    return found.filter { $0.value.waits(now) }.map { ($0.key, $0.value.app) }
  }

  /// Android may keep a notification that the person cleared here, such as an ongoing one.
  public mutating func clear(_ id: String) {
    clicks[id] = nil
    cleared.insert(id)
  }

  /// True if the next version must arrive without a banner or sound.
  public func wasCleared(_ id: String) -> Bool { cleared.contains(id) }

  public mutating func remove(_ id: String) {
    clicks[id] = nil
    cleared.remove(id)
  }

  public mutating func removeAll() { self = Self() }
}

enum AlertText {
  /// Removes characters that can reorder or hide text, then cuts it to `limit` UTF-16 units
  /// without splitting a character. Line breaks become spaces unless `lines` is set.
  static func clean(_ text: String, limit: Int, lines: Bool = false) -> String {
    var scalars = String.UnicodeScalarView()
    var previous: Unicode.Scalar?
    for scalar in text.unicodeScalars {
      defer { previous = scalar }
      switch scalar.properties.generalCategory {
      case .lineSeparator, .paragraphSeparator: scalars.append(lines ? "\n" : " ")
      case .control where scalar == "\n" && previous == "\r": continue
      case .control where scalar == "\n" || scalar == "\r": scalars.append(lines ? "\n" : " ")
      case .control where scalar == "\t": scalars.append(" ")
      // The two joiners are part of ordinary spelling and emoji.
      case .format where scalar == "\u{200C}" || scalar == "\u{200D}": scalars.append(scalar)
      // Apple's logo is a private-use character.
      case .control, .format, .privateUse, .surrogate: continue
      default: scalars.append(scalar)
      }
    }
    var result = ""
    var length = 0
    for character in String(scalars).trimmingCharacters(in: .whitespacesAndNewlines) {
      length += character.utf16.count
      if length > limit { break }
      result.append(character)
    }
    return result
  }
}

extension GuestClient {
  public func notificationAccess(request: Bool) async throws -> Bool {
    let op = request ? "notifications.request" : "notifications.status"
    // Asking opens a settings page in Android.
    return try await withNotificationSocket(
      NotificationRequest(op: op), timeout: request ? nil : replyTimeout
    ) { socket in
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
    try await withNotificationSocket(NotificationRequest(op: "notifications.watch")) { socket in
      while true {
        let event = try await NotificationReply.read(from: socket).notification()
        await receive(event)
        if case .disconnected = event { return }
      }
    }
  }

  public func dismissNotification(_ id: String) async throws {
    try await withNotificationSocket(
      NotificationRequest(op: "notifications.dismiss", id: id), timeout: replyTimeout
    ) {
      _ = try await NotificationReply.read(from: $0)
    }
  }

  public func openNotification(_ id: String, app: GuestApp, display: Int) async throws {
    let request = NotificationRequest(
      op: "notifications.open", id: id, package: app.package, activity: app.activity, display: display)
    try await withNotificationSocket(request, timeout: replyTimeout) {
      _ = try await NotificationReply.read(from: $0)
    }
  }

  private func withNotificationSocket<T: Sendable>(
    _ request: NotificationRequest, timeout: Duration? = nil,
    _ body: (GuestSocket) async throws -> T
  ) async throws -> T {
    let socket = try GuestSocket()
    let deadline = socket.expire(after: timeout)
    defer { deadline?.cancel() }
    return try await withTaskCancellationHandler {
      try await notificationIO {
        let payload = try JSONEncoder().encode(request)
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

private struct NotificationRequest: Encodable, Sendable {
  let v = 1
  let op: String
  var id: String?
  var package: String?
  var activity: String?
  var display: Int?
}

private struct NotificationReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let code: String?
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
        if reply.code == "locked" { throw GuestError.locked }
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
    return .posted(
      id: id, package: AlertText.clean(package, limit: GuestLimits.alertTitle),
      label: AlertText.clean(label, limit: GuestLimits.alertLabel),
      title: AlertText.clean(title, limit: GuestLimits.alertTitle),
      text: AlertText.clean(text, limit: GuestLimits.alertText, lines: true))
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
