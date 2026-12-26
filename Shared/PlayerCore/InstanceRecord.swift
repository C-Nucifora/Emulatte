import Foundation
import ImageStore

/// The app's own file about one Android instance, `Instance.json` in the
/// instance's folder beside the engine's files. The engine leaves it alone.
///
/// The folder's name is the instance's identity. It stays the same through every
/// update, unlike the digest of the images.
public struct InstanceRecord: Codable, Equatable, Sendable {
  public static let fileName = "Instance.json"
  public static let currentFormat = 1

  /// What the app needs to remember about a release once its package is gone.
  public struct Release: Codable, Equatable, Sendable {
    public let version: String
    public let sequence: Int
    /// The identity of the image set. The app passes it to the engine as `--label`.
    public let identity: String
    public let android: AndroidFacts

    public init(version: String, sequence: Int, identity: String, android: AndroidFacts) {
      self.version = version
      self.sequence = sequence
      self.identity = identity
      self.android = android
    }

    public init(_ release: ImageRelease) {
      self.init(
        version: release.version, sequence: release.sequence, identity: release.identity,
        android: release.android)
    }

    /// The engine identifies the disks and their key. Only a distinct,
    /// well-formed fingerprint can identify their guest during confirmation.
    func identifiesPending(_ state: InstanceState, previous: Release?) -> Bool {
      guard state.kind == .pending, !identity.isEmpty, state.current?.label == identity,
        state.previous?.label != identity, state.boot == .green(key: android.avbKeySha256),
        AndroidFacts.isFingerprint(android.fingerprint),
        previous?.android.fingerprint != android.fingerprint else { return false }
      return state.android == nil || state.android?.patch == android.securityPatch
    }
  }

  /// The last update that this instance went back from.
  public struct WentBack: Codable, Equatable, Sendable {
    public let identity: String
    public let version: String?
    public let date: Date
    /// The app went back by itself because the release failed its check.
    public let automatic: Bool
  }

  /// Saved before launching the engine. Only confirmation of these exact
  /// previous disks proves that the return finished.
  struct ReturnIntent: Codable, Equatable, Sendable {
    let current: InstanceState.Disks?
    let previous: InstanceState.Disks
    let identity: String?
    let automatic: Bool
    let date: Date
    let id: UUID
  }

  var returning: ReturnIntent?
  public private(set) var returnNotice: UUID?

  public mutating func dismissReturnNotice(_ id: UUID) {
    if returnNotice == id { returnNotice = nil }
  }

  public var format = InstanceRecord.currentFormat
  public let id: UUID
  public var name: String
  public var displayName: String { "\(InstanceText.isolatedName(name)) · \(id.uuidString.prefix(8))" }
  public let created: Date
  /// The release that the instance runs. Nil for images from a folder someone
  /// chose, which have no sequence and no signed facts.
  public var release: Release?
  /// The release of an update that has not been confirmed.
  public var waiting: Release?
  public var wentBack: WentBack?
  /// Settings that belong to this instance, by the name of the part that owns them.
  public var settings: [String: JSONValue] = [:]

  public init(id: UUID = UUID(), name: String, created: Date = .now, release: Release? = nil) {
    self.id = id
    self.name = name
    // Whole seconds, so a record reads back equal to what was written.
    self.created = Date(timeIntervalSince1970: created.timeIntervalSince1970.rounded(.down))
    self.release = release
  }

  /// The engine's labels say which release runs and which one waits. The record
  /// follows them, so a crash or a quit at any point leaves nothing to repair by
  /// hand. `known` are other releases the app can vouch for, such as the one in
  /// the image store.
  public mutating func follow(_ state: InstanceState, known: [Release] = []) {
    let saved = [release, waiting].compactMap { $0 }
    func find(_ disks: InstanceState.Disks?, pending: Bool = false) -> Release? {
      guard let label = disks?.label, !label.isEmpty else { return nil }
      // A verified package can repair a stale note. Conflicting local notes
      // alone cannot identify the release that will lose its rollback copy.
      if let verified = known.first(where: {
        $0.identity == label && (!pending || $0.identifiesPending(state, previous: release))
      }) { return verified }
      let matches = saved.filter { $0.identity == label }
      return matches.first == matches.last ? matches.first : nil
    }
    switch state.kind {
    case .confirmed:
      if let returning, state.current == returning.previous {
        if let identity = returning.identity {
          wentBack = WentBack(
            identity: identity, version: waiting?.identity == identity ? waiting?.version : nil,
            date: returning.date, automatic: returning.automatic)
        }
        returnNotice = returning.automatic ? returning.id : nil
      }
      returning = nil
      release = find(state.current)
      waiting = nil
    case .pending:
      // The engine may still be switching disks after the app relaunched.
      if returning?.current != state.current || returning?.previous != state.previous {
        returning = nil
      }
      returnNotice = nil
      release = find(state.previous)
      waiting = find(state.current, pending: true)
    case .none:
      returning = nil
      returnNotice = nil
      // Nothing is installed yet. `release` says what the first start will install.
      waiting = nil
    case .oldLayout, .newLayout, .damaged, .other:
      break
    }
  }
}

extension InstanceRecord {
  public func setting<Value: Decodable>(_ key: String, as type: Value.Type = Value.self) -> Value? {
    guard let value = settings[key], let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  public mutating func set<Value: Encodable>(_ value: Value, for key: String) throws {
    let data = try JSONEncoder().encode(value)
    settings[key] = try JSONDecoder().decode(JSONValue.self, from: data)
  }

  private static let lock = NSLock()

  private static var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  private static var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  /// Nil if the folder has no record. Throws for one that this app can't read,
  /// so nobody writes a new one over it.
  public static func read(in folder: URL) throws -> InstanceRecord? {
    let file = folder.appending(path: fileName)
    var info = stat()
    if lstat(file.path, &info) == 0, info.st_mode & S_IFMT != S_IFREG {
      throw PlayerError("Check the file at \(file.path). Emulatte needs a regular file.")
    }
    guard let data = FileManager.default.contents(atPath: file.path) else {
      if FileManager.default.fileExists(atPath: file.path) {
        throw PlayerError(
          "This Mac account may not read \(fileName) in this Android instance's folder. Show the folder in the Finder and check the file's permissions.")
      }
      return nil
    }
    guard let record = try? decoder.decode(InstanceRecord.self, from: data) else {
      throw PlayerError(
        "\(fileName) in this Android instance's folder is not what Emulatte wrote. Restore the file from a backup, or move it away to let Emulatte write a new one. Your apps and data are not in that file.")
    }
    guard record.format <= currentFormat else {
      throw PlayerError(
        "A newer version of Emulatte wrote \(fileName) in this Android instance's folder. Update Emulatte to use this instance.")
    }
    guard record.id.uuidString == folder.lastPathComponent else {
      throw PlayerError(
        "\(fileName) in this Android instance's folder belongs to another instance. Restore the whole folder from a backup.")
    }
    return record
  }

  public func write(in folder: URL) throws {
    let file = folder.appending(path: Self.fileName)
    do {
      try Self.encoder.encode(self).write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    } catch {
      throw PlayerError(
        "Emulatte couldn't save \(Self.fileName) in this Android instance's folder. Check free space and the folder's permissions.")
    }
  }

  /// The caller holds Instance.lock. Compare the bytes as well as excluding
  /// concurrent settings writes, so even unknown fields prevent removal.
  func discardIfUnchanged(in folder: URL) -> Bool {
    Self.lock.lock()
    defer { Self.lock.unlock() }
    let file = folder.appending(path: Self.fileName)
    guard let expected = try? Self.encoder.encode(self),
      FileManager.default.contents(atPath: file.path) == expected
    else { return false }
    return unlink(file.path) == 0
  }

  /// A folder put back from the Trash must not re-enable sharing. Exclude
  /// settings writes through the move and undo our edit if the move fails.
  static func moveWithoutSettings(in entry: InstanceEntry, move: (URL) throws -> URL?) throws -> URL? {
    let folder = entry.folder
    lock.lock()
    defer { lock.unlock() }
    guard let original = try read(in: folder), !original.settings.isEmpty else {
      return try move(folder)
    }
    var cleared = original
    cleared.settings = [:]
    try cleared.write(in: folder)
    do {
      return try move(folder)
    } catch {
      // Never put the original permissions in a replacement folder.
      guard entry.stillPresent() else { throw error }
      do {
        try original.write(in: folder)
      } catch {
        throw PlayerError(
          "Emulatte couldn’t move this instance to the Trash or restore its settings. The settings were cleared. Camera sharing, local network access, clipboard sharing, notifications, location and accessibility sharing are off.")
      }
      throw error
    }
  }

  /// Reads, changes and writes the record in one step. Two parts of the app can
  /// save their settings at the same time.
  @discardableResult
  public static func update(in folder: URL, _ change: (inout InstanceRecord) throws -> Void) throws
    -> InstanceRecord?
  {
    lock.lock()
    defer { lock.unlock() }
    guard var record = try read(in: folder) else { return nil }
    let before = record
    try change(&record)
    if record != before { try record.write(in: folder) }
    return record
  }
}

/// Any JSON value. The record keeps settings that this version doesn't know.
public enum JSONValue: Codable, Equatable, Sendable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object([String: JSONValue])

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSONValue].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: JSONValue].self))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .number(let value):
      // Whole numbers stay whole, so an Int setting reads back as one.
      if let whole = Int64(exactly: value) { try container.encode(whole) } else { try container.encode(value) }
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }
}
