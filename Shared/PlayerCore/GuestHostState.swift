import Foundation

/// The Mac settings that Android should match. A nil item is left as Android has it.
public struct GuestHostState: Equatable, Sendable {
  public enum Item: String, CaseIterable, Sendable {
    case appearance, languages, hour24, fontScale, reduceMotion, increaseContrast

    /// Switched together. Older guest images do not know them.
    public static let accessibility: Set<Item> = [.reduceMotion, .increaseContrast]
  }

  public enum Appearance: String, Sendable {
    case light, dark
  }

  public var appearance: Appearance?
  public var languages: [String]?
  public var hour24: Bool?
  public var fontScale: Double?
  public var reduceMotion: Bool?
  public var increaseContrast: Bool?

  public init(
    appearance: Appearance? = nil, languages: [String]? = nil, hour24: Bool? = nil,
    fontScale: Double? = nil, reduceMotion: Bool? = nil, increaseContrast: Bool? = nil
  ) {
    self.appearance = appearance
    self.languages = languages
    self.hour24 = hour24
    self.fontScale = fontScale
    self.reduceMotion = reduceMotion
    self.increaseContrast = increaseContrast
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
  /// The items that Android still takes from the Mac, and the ones the guest
  /// image is too old to know. The user changed the rest in Android.
  case applied(
    following: Set<GuestHostState.Item>, unsupported: Set<GuestHostState.Item> = [])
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
  /// What the next request asks Android to give back. A number tells a later wish
  /// from an earlier one for the same item.
  public private(set) var resume: [GuestHostState.Item: Int]
  private var wishes = 0
  public var pendingResume: Set<GuestHostState.Item> { Set(resume.keys) }
  public private(set) var held: Set<GuestHostState.Item> = []
  /// Items the connected guest image does not know.
  public private(set) var unsupported: Set<GuestHostState.Item> = []

  public init(
    off: Set<GuestHostState.Item> = optIn, pendingResume: Set<GuestHostState.Item> = []
  ) {
    self.off = off
    resume = Dictionary(uniqueKeysWithValues: pendingResume.map { ($0, 0) })
  }

  public func isOn(_ item: GuestHostState.Item) -> Bool {
    !off.contains(item) && !held.contains(item)
  }

  /// Turning an item on also takes it back from a change made in Android.
  public mutating func set(_ item: GuestHostState.Item, on: Bool) {
    if on {
      off.remove(item)
      held.remove(item)
      wishes += 1
      resume[item] = wishes
    } else {
      off.insert(item)
      resume[item] = nil
    }
  }

  /// Drops the items that are switched off.
  public func outgoing(_ state: GuestHostState) -> GuestHostState {
    var result = state
    if off.contains(.appearance) { result.appearance = nil }
    if off.contains(.languages) { result.languages = nil }
    if off.contains(.hour24) { result.hour24 = nil }
    if off.contains(.fontScale) { result.fontScale = nil }
    if off.contains(.reduceMotion) { result.reduceMotion = nil }
    if off.contains(.increaseContrast) { result.increaseContrast = nil }
    return result
  }

  /// `resumed` is `resume` as the request had it. A switch turned on while that
  /// request was in flight stays pending, also if the request had the same switch.
  public mutating func received(
    _ result: GuestHostStateSync, resumed: [GuestHostState.Item: Int]
  ) {
    let answered = { (item: GuestHostState.Item, wish: Int) in resumed[item] == wish }
    switch result {
    case .applied(let following, let missing):
      resume = resume.filter { !answered($0.key, $0.value) }
      unsupported = missing
      held = Set(GuestHostState.Item.allCases).subtracting(following).subtracting(pendingResume)
        .subtracting(missing)
    case .rejected:
      // Asking again with every later change could override a newer choice.
      resume = resume.filter { !answered($0.key, $0.value) }
    case .unsupported:
      break
    }
  }

  /// What Android holds is unknown until it answers again.
  public mutating func disconnected() {
    held = []
    unsupported = []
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

  private let support: URL
  private static let recovered = "hostStateRequiresOptIn"

  public init(defaults: UserDefaults = .standard, support: URL = PlayerPaths.support) {
    self.defaults = defaults
    self.support = support
  }

  public subscript(instance: UUID) -> HostStateFollowing {
    get {
      let current = saved
      if let entry = current.value?[instance.uuidString] {
        return HostStateFollowing(
          off: Set(entry.off.compactMap(GuestHostState.Item.init(rawValue:))),
          pendingResume: Set(entry.resume.compactMap(GuestHostState.Item.init(rawValue:))))
      }
      let disabled = HostStateFollowing(off: Set(GuestHostState.Item.allCases))
      if case .damaged = current { return disabled }
      return defaults.bool(forKey: Self.recovered) ? disabled : HostStateFollowing()
    }
    nonmutating set {
      let current = saved
      guard current.canReplace else { return }
      var instances = current.value ?? [:]
      instances[instance.uuidString] = Saved(
        off: newValue.off.map(\.rawValue).sorted(),
        resume: newValue.pendingResume.map(\.rawValue).sorted())
      guard instances.count <= 4_096, let data = try? JSONEncoder().encode(instances),
        data.count <= 4 << 20 else { return }
      // Saving one instance must not re-enable following for the others.
      if case .damaged = current { defaults.set(true, forKey: Self.recovered) }
      defaults.set(data, forKey: Self.key)
    }
  }

  var readable: Bool { saved.value != nil }

  private var saved: SavedRecord<[String: Saved]> {
    .json(Self.key, defaults: defaults,
          message: "Emulatte couldn’t read which Mac settings Android should follow. Match this Mac is off for existing and new Android instances. Turn on the settings you want in Android Runtime.",
          bytes: 4 << 20, keys: 4_096, values: 65_536, support: support)
  }
}

#if canImport(Darwin)
extension GuestClient {
  /// Sends the Mac's settings to Android. `resume` takes items back after a
  /// change made in Android. Returns `.unsupported` if an older guest image does
  /// not know `host.state`.
  public func setHostState(
    _ state: GuestHostState, resume: Set<GuestHostState.Item> = []
  ) async throws -> GuestHostStateSync {
    do {
      return try await sendHostState(state, resume: resume)
    } catch GuestError.rejected(let reason)
      where reason == "resume holds an unknown item"
      && !resume.isDisjoint(with: GuestHostState.Item.accessibility)
    {
      // A guest from before these items rejects the whole request over their
      // names. It ignores their fields, so only `resume` has to change.
      return try await sendHostState(
        state, resume: resume.subtracting(GuestHostState.Item.accessibility))
    }
  }

  private func sendHostState(
    _ state: GuestHostState, resume: Set<GuestHostState.Item>
  ) async throws -> GuestHostStateSync {
    let resumed = GuestHostState.Item.allCases.filter(resume.contains).map(\.rawValue)
    let payload = try JSONEncoder().encode(
      HostStateRequest(
        appearance: state.appearance?.rawValue, languages: state.languages, hour24: state.hour24,
        fontScale: state.fontScale, reduceMotion: state.reduceMotion,
        increaseContrast: state.increaseContrast, resume: resumed.isEmpty ? nil : resumed))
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
    guard let reply = try? CheckedJSON(body, bytes: 16 << 20).decode(HostStateReply.self), reply.v == 1
    else { throw GuestError.invalidReply }
    if reply.ok {
      guard let names = reply.following else { throw GuestError.invalidReply }
      let following = Set(names.compactMap(GuestHostState.Item.init(rawValue:)))
      // A guest that knows the newer items says which ones it has stopped, so
      // every item it knows is in one list or the other.
      let known =
        reply.held.map { following.union($0.compactMap(GuestHostState.Item.init(rawValue:))) }
      let unsupported = GuestHostState.Item.accessibility.subtracting(known ?? [])
      return .applied(following: following, unsupported: unsupported)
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
    // The 10 s is a guess.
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
  let reduceMotion: Bool?
  let increaseContrast: Bool?
  let resume: [String]?
}

private struct HostStateReply: Decodable, Sendable {
  let v: Int
  let ok: Bool
  let error: String?
  let following: [String]?
  let held: [String]?
}
#endif
