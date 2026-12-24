import Foundation

/// The Mac settings that Android should match. A nil item is left as Android has it.
public struct GuestHostState: Equatable, Sendable {
  public enum Item: String, CaseIterable, Sendable {
    case appearance, languages, hour24, fontScale
  }

  public enum Appearance: String, Sendable {
    case light, dark
  }

  public var appearance: Appearance?
  public var languages: [String]?
  public var hour24: Bool?
  public var fontScale: Double?

  public init(
    appearance: Appearance? = nil, languages: [String]? = nil, hour24: Bool? = nil,
    fontScale: Double? = nil
  ) {
    self.appearance = appearance
    self.languages = languages
    self.hour24 = hour24
    self.fontScale = fontScale
  }

  /// The Mac's preferred languages as Android should list them. A tag without a
  /// region gets the Mac's. If the first tag names another region, its language
  /// stays and the Mac's region goes in the `rg` extension, which Android uses
  /// for things like the first day of the week and measurement units.
  public static func languageTags(preferred: [String], region: String?) -> [String] {
    var seen = Set<String>()
    return preferred.enumerated().compactMap { index, tag -> String? in
      let result = region.map { localize(tag, region: $0, first: index == 0) } ?? tag
      return seen.insert(result).inserted ? result : nil
    }
  }

  private static func localize(_ tag: String, region: String, first: Bool) -> String {
    var parts = tag.split(separator: "-").map(String.init)
    // Extensions are the sender's own choice, so leave such a tag alone.
    guard region.count == 2, !parts.isEmpty, !parts.contains(where: { $0.count == 1 }) else {
      return tag
    }
    var index = 1
    while index < parts.count, parts[index].count == 4, parts[index].allSatisfy(\.isLetter) {
      index += 1
    }
    let own = index < parts.count ? parts[index] : ""
    if (own.count == 2 && own.allSatisfy(\.isLetter))
      || (own.count == 3 && own.allSatisfy(\.isNumber))
    {
      guard first, own.caseInsensitiveCompare(region) != .orderedSame else { return tag }
      return tag + "-u-rg-\(region.lowercased())zzzz"
    }
    parts.insert(region, at: index)
    return parts.joined(separator: "-")
  }

  /// Takes the pattern that `DateFormatter` makes from the template "j", which
  /// follows the Mac's 24-hour setting.
  public static func uses24Hour(pattern: String) -> Bool {
    pattern.contains("H") || pattern.contains("k")
  }
}

/// Android's first four font sizes. macOS has no system-wide font scale to read.
public enum HostTextSize: String, CaseIterable, Identifiable, Sendable {
  case small, standard, large, largest

  public var id: String { rawValue }

  public var label: String {
    switch self {
    case .small: "Small"
    case .standard: "Default"
    case .large: "Large"
    case .largest: "Largest"
    }
  }

  public var fontScale: Double {
    switch self {
    case .small: 0.85
    case .standard: 1.0
    case .large: 1.15
    case .largest: 1.3
    }
  }
}

public enum GuestHostStateSync: Equatable, Sendable {
  /// The items that Android still takes from the Mac. The user changed the
  /// others in Android.
  case applied(following: Set<GuestHostState.Item>)
  /// Android answered but could not apply something.
  case rejected(String)
  case unsupported
}

/// The Mac's side of the follow rule: which items are switched off here, which
/// ones Android holds for the user, and which to take back.
public struct HostStateFollowing: Equatable, Sendable {
  /// Off until the user turns them on. Every Android app can read these, and
  /// they say something about who and where the user is.
  public static let optIn: Set<GuestHostState.Item> = [.languages, .hour24]

  public private(set) var off: Set<GuestHostState.Item>
  public private(set) var pendingResume: Set<GuestHostState.Item>
  public private(set) var held: Set<GuestHostState.Item> = []

  public init(
    off: Set<GuestHostState.Item> = optIn, pendingResume: Set<GuestHostState.Item> = []
  ) {
    self.off = off
    self.pendingResume = pendingResume
  }

  public func isOn(_ item: GuestHostState.Item) -> Bool {
    !off.contains(item) && !held.contains(item)
  }

  /// Turning an item on also takes it back from a change made in Android.
  public mutating func set(_ item: GuestHostState.Item, on: Bool) {
    if on {
      off.remove(item)
      held.remove(item)
      pendingResume.insert(item)
    } else {
      off.insert(item)
      pendingResume.remove(item)
    }
  }

  /// Drops the items that are switched off.
  public func outgoing(_ state: GuestHostState) -> GuestHostState {
    var result = state
    if off.contains(.appearance) { result.appearance = nil }
    if off.contains(.languages) { result.languages = nil }
    if off.contains(.hour24) { result.hour24 = nil }
    if off.contains(.fontScale) { result.fontScale = nil }
    return result
  }

  /// `resumed` is what the request asked to take back. A switch turned on while
  /// that request was in flight stays pending.
  public mutating func received(
    _ result: GuestHostStateSync, resumed: Set<GuestHostState.Item>
  ) {
    switch result {
    case .applied(let following):
      pendingResume.subtract(resumed)
      held = Set(GuestHostState.Item.allCases).subtracting(following).subtracting(pendingResume)
    case .rejected:
      // Asking again with every later change could override a newer choice.
      pendingResume.subtract(resumed)
    case .unsupported:
      break
    }
  }

  /// What Android holds is unknown until it answers again.
  public mutating func disconnected() {
    held = []
  }
}

/// Remembers the switches of each Android instance.
public struct HostStateStore {
  static let key = "hostStateSwitches"
  private let defaults: UserDefaults

  private struct Saved: Codable {
    let off: [String]
    let resume: [String]
  }

  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public subscript(instance: UUID) -> HostStateFollowing {
    get {
      guard let saved = all[instance.uuidString] else { return HostStateFollowing() }
      return HostStateFollowing(
        off: Set(saved.off.compactMap(GuestHostState.Item.init(rawValue:))),
        pendingResume: Set(saved.resume.compactMap(GuestHostState.Item.init(rawValue:))))
    }
    nonmutating set {
      var instances = all
      instances[instance.uuidString] = Saved(
        off: newValue.off.map(\.rawValue).sorted(),
        resume: newValue.pendingResume.map(\.rawValue).sorted())
      if let data = try? JSONEncoder().encode(instances) { defaults.set(data, forKey: Self.key) }
    }
  }

  private var all: [String: Saved] {
    defaults.data(forKey: Self.key).flatMap {
      try? JSONDecoder().decode([String: Saved].self, from: $0)
    } ?? [:]
  }
}

extension GuestClient {
  /// Sends the Mac's settings to Android. `resume` takes items back after a
  /// change made in Android. Returns `.unsupported` if an older guest image does
  /// not know `host.state`.
  public func setHostState(
    _ state: GuestHostState, resume: Set<GuestHostState.Item> = []
  ) async throws -> GuestHostStateSync {
    let resumed = GuestHostState.Item.allCases.filter(resume.contains).map(\.rawValue)
    let payload = try JSONEncoder().encode(
      HostStateRequest(
        appearance: state.appearance?.rawValue, languages: state.languages, hour24: state.hour24,
        fontScale: state.fontScale, resume: resumed.isEmpty ? nil : resumed))
    let socket = try GuestSocket()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            try socket.connect(path: socketPath)
            var size = UInt32(payload.count).bigEndian
            try socket.write(withUnsafeBytes(of: &size) { Data($0) })
            try socket.write(payload)
            continuation.resume(returning: try Self.receiveHostStateReply(socket))
          } catch {
            continuation.resume(throwing: socket.isCancelled ? CancellationError() : error)
          }
        }
      }
    } onCancel: {
      socket.cancel()
    }
  }

  private static func receiveHostStateReply(_ socket: GuestSocket) throws -> GuestHostStateSync {
    let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
    let body = try socket.read(count)
    guard let reply = try? JSONDecoder().decode(HostStateReply.self, from: body), reply.v == 1
    else { throw GuestError.invalidReply }
    if reply.ok {
      guard let following = reply.following else { throw GuestError.invalidReply }
      return .applied(following: Set(following.compactMap(GuestHostState.Item.init(rawValue:))))
    }
    let reason = reply.error?.trimmingCharacters(in: .whitespacesAndNewlines)
    if reason?.lowercased() == "unknown operation" { return .unsupported }
    throw GuestError.rejected(reply.error ?? "Android declined the request.")
  }
}

/// Tracks `host.state` support for one Android session so an older guest is
/// asked once and then left alone.
public actor GuestHostStateSession {
  private let guest: GuestClient
  public private(set) var isSupported = true

  public init(guest: GuestClient) {
    self.guest = guest
  }

  /// Returns nil if Android did not answer. A later call can try again.
  public func sync(
    _ state: GuestHostState, resume: Set<GuestHostState.Item> = [],
    timeout: Duration = .seconds(10)
  ) async -> GuestHostStateSync? {
    guard isSupported else { return .unsupported }
    do {
      let result = try await withThrowingTaskGroup(of: GuestHostStateSync.self) { group in
        group.addTask { [guest] in try await guest.setHostState(state, resume: resume) }
        group.addTask {
          try await Task.sleep(for: timeout)
          throw GuestError.unavailable
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
      }
      if result == .unsupported { isSupported = false }
      return result
    } catch GuestError.rejected(let reason) {
      return .rejected(reason)
    } catch {
      return nil
    }
  }
}

private struct HostStateRequest: Encodable, Sendable {
  let v = 1
  let op = "host.state"
  let appearance: String?
  let languages: [String]?
  let hour24: Bool?
  let fontScale: Double?
  let resume: [String]?
}

private struct HostStateReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let error: String?
  let following: [String]?
}
