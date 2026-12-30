#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import ImageStore
import RecordIO

/// The app's own file about one Android instance, `Instance.json` in the
/// instance's folder beside the engine's files. The engine leaves it alone.
///
/// The folder's name is the instance's identity. It stays the same through every
/// update, unlike the digest of the images.
public struct InstanceRecord: Codable, Equatable, Sendable {
  static let fileBytes = 4 << 20

  @discardableResult
  static func checkSize(_ data: Data) throws -> CheckedJSON {
    try CheckedJSON(data, bytes: fileBytes, values: 65_536)
  }

  public static let fileName = "Instance.json"
  static let setAsideName = "Instance.json.set-aside"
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
    return try? Self.checkSize(data).decode(type)
  }

  public mutating func set<Value: Encodable>(_ value: Value, for key: String) throws {
    let data = try JSONEncoder().encode(value)
    settings[key] = try Self.checkSize(data).decode(JSONValue.self)
  }

  private static let lock = NSLock()
  // A lookup can run inside a settings transaction and cannot take its lock twice.
  private static let replacementLock = NSLock()

  private static var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  // A failed decode alone can't distinguish two different unreadable files,
  // or a file that appeared while the question was open.
  enum FileState: Sendable, Equatable {
    case missing, setAside, unsafe
    case present(device: dev_t, inode: ino_t, seconds: Int, nanoseconds: Int)

    static func inspect(_ folder: URL) -> Self {
      let path = folder.appending(path: fileName).path
      var info = stat()
      guard lstat(path, &info) == 0 else {
        guard errno == ENOENT else { return .unsafe }
        if lstat(folder.appending(path: setAsideName).path, &info) == 0 { return .setAside }
        return errno == ENOENT ? .missing : .unsafe
      }
      return checked(info, at: path)
    }

    static func checked(_ status: stat, at path: String) -> Self {
      var info = status
      // A lookup can return the old inode after its last link is gone.
      // Keep another save from replacing the file during this second lookup.
      if info.st_nlink == 0 {
        guard replacementLock.withLock({ lstat(path, &info) == 0 }) else { return .unsafe }
      }
      guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
        return .unsafe
      }
      #if canImport(Darwin)
        let changed = info.st_ctimespec
      #else
        let changed = info.st_ctim
      #endif
      return .present(
        device: info.st_dev, inode: info.st_ino, seconds: changed.tv_sec, nanoseconds: changed.tv_nsec)
    }
  }

  enum Contents: Equatable, Sendable {
    case record(InstanceRecord)
    case newer
  }

  /// Nil if the folder has no record. Throws for one that this app can't read,
  /// so nobody writes a new one over it.
  public static func read(in folder: URL) throws -> InstanceRecord? {
    switch try contents(in: folder, state: .inspect(folder)) {
    case .record(let record): return record
    case .newer: throw PlayerError(InstanceText.newerRecord)
    case nil: return nil
    }
  }

  // Only a managed folder listing or removal supplies the original ID.
  // Ordinary reads still require the folder name to match the record.
  static func contents(in folder: URL, state: FileState, expectedID: UUID? = nil) throws -> Contents? {
    let file = folder.appending(path: fileName)
    switch state {
    case .missing: return nil
    case .setAside: throw PlayerError(InstanceText.recordSetAside)
    case .unsafe: throw PlayerError(InstanceText.unsafeRecord)
    case .present: break
    }
    let document: CheckedJSON
    do {
      document = try checkSize(RecordFile.read(file, limit: fileBytes))
    } catch JSONScan.Failure.tooLarge {
      throw PlayerError(
        "Emulatte can’t open this Android because its settings file is larger than Emulatte reads. Restore Instance.json from a backup or move it out of the folder to start with fresh settings. Your apps and data are separate.")
    } catch JSONScan.Failure.malformed {
      throw PlayerError(
        "Emulatte can’t read this Android’s settings file, Instance.json. Restore it from a backup or move it out of the folder to start with fresh settings. Your apps and data are separate.")
    } catch {
      throw PlayerError(
        "Emulatte can’t read this Android’s settings file, \(fileName). Check the file’s permissions in the Finder.")
    }
    guard let record = try? document.decode(InstanceRecord.self, dates: .iso8601) else {
      // A future format may also change fields required by this version.
      struct Header: Decodable { let format: Int }
      if let header = try? document.decode(Header.self), header.format > currentFormat {
        return .newer
      }
      throw PlayerError(
        "Emulatte can’t read this Android’s settings file, \(fileName). Restore it from a backup or move it out of the folder to start with fresh settings. Your apps and data are separate.")
    }
    guard record.format <= currentFormat else { return .newer }
    guard record.id.uuidString == (expectedID?.uuidString ?? folder.lastPathComponent) else {
      throw PlayerError(
        "This Android’s settings file, \(fileName), belongs to another instance. Restore the whole folder from a backup.")
    }
    return .record(record)
  }

  public func write(in folder: URL) throws {
    try write(in: folder, using: Self.writeData)
  }

  static func writeData(_ data: Data, to file: URL) throws {
    try replacementLock.withLock {
      try data.write(to: file, options: .atomic)
    }
  }

  func write(in folder: URL, using writeData: (Data, URL) throws -> Void) throws {
    let file = folder.appending(path: Self.fileName)
    do {
      let data = try Self.encoder.encode(self)
      try Self.checkSize(data)
      try writeData(data, file)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    } catch {
      if FullDisk.isCause(of: error) {
        throw PlayerError(
          "There isn’t enough space to save Android’s settings. Free up space on your Mac and try again.")
      }
      throw PlayerError(
        "Emulatte couldn’t save this Android’s settings file, \(Self.fileName). Check free space and the folder's permissions.")
    }
  }

  /// The caller holds Instance.lock. Compare the bytes as well as excluding
  /// concurrent settings writes, so even unknown fields prevent removal.
  func discardIfUnchanged(in folder: URL) -> Bool {
    Self.lock.lock()
    defer { Self.lock.unlock() }
    let file = folder.appending(path: Self.fileName)
    guard let expected = try? Self.encoder.encode(self),
      (try? RecordFile.read(file, limit: Self.fileBytes)) == expected
    else { return false }
    return unlink(file.path) == 0
  }

  /// A folder put back from the Trash must not re-enable sharing. Exclude
  /// settings writes through the move and undo our edit if the move fails.
  static func moveWithoutSettings(in entry: InstanceEntry, move: (URL) throws -> URL?) throws -> URL? {
    let folder = entry.folder
    lock.lock()
    defer { lock.unlock() }
    try entry.checkRemovalRecord()
    if entry.needsRecordSetAside { return try moveWithRecordSetAside(entry, move: move) }
    guard let original = entry.record, !original.settings.isEmpty else {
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
        if entry.setAside != nil {
          throw PlayerError(
            "Emulatte couldn’t move this folder to the Trash or restore its settings. The settings were cleared. Camera sharing and local network access are off for this folder.")
        }
        throw PlayerError(
          "Emulatte couldn’t move this instance to the Trash or restore its settings. The settings were cleared. Camera sharing, local network access, clipboard sharing, notifications and location sharing are off. Android sound is back at full volume and unmuted.")
      }
      throw error
    }
  }

  static func renameExclusively(_ from: URL, _ to: URL) -> Bool {
    #if canImport(Darwin)
      return renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0
    #else
      // Linux tests use a hard link for exclusive creation on the same volume.
      guard link(from.path, to.path) == 0 else { return false }
      return unlink(from.path) == 0
    #endif
  }

  private static func moveWithRecordSetAside(
    _ entry: InstanceEntry, move: (URL) throws -> URL?
  ) throws -> URL? {
    let folder = entry.folder
    let file = folder.appending(path: fileName)
    let saved = folder.appending(path: setAsideName)
    guard renameExclusively(file, saved) else {
      throw PlayerError(errno == EEXIST ? InstanceText.recordConflict : InstanceText.cannotSetAsideRecord)
    }
    do {
      return try move(folder)
    } catch {
      // Never restore over a new record or into a replacement folder.
      var info = stat()
      guard entry.stillPresent(), case .present(let device, let inode, _, _) = entry.recordFile,
        lstat(saved.path, &info) == 0, info.st_dev == device, info.st_ino == inode,
        renameExclusively(saved, file)
      else { throw PlayerError(InstanceText.cannotRestoreRecord) }
      throw error
    }
  }

  /// Reads, changes and writes the record in one step. Two parts of the app can
  /// save their settings at the same time.
  @discardableResult
  public static func update(in folder: URL, _ change: (inout InstanceRecord) throws -> Void) throws
    -> InstanceRecord?
  {
    try update(in: folder, recoveringIn: nil, change)
  }

  static func update(
    in folder: URL, recoveringIn support: URL?,
    creating initial: InstanceRecord? = nil,
    writeReplacement: (InstanceRecord, URL) throws -> Void = { try $0.write(in: $1) },
    _ change: (inout InstanceRecord) throws -> Void
  ) throws -> InstanceRecord? {
    lock.lock()
    defer { lock.unlock() }
    if let support, let id = UUID(uuidString: folder.lastPathComponent) {
      var fresh = InstanceRecord(id: id, name: "Android")
      let replaced = try RecoveredSettings.withUserAction {
        // The library already shows the thrown save error.
        try RecoveredSettings.moveLargeFile(
          folder.appending(path: fileName), record: "Instance." + id.uuidString,
          support: support, reportFailure: false, replace: {
            try change(&fresh)
            try writeReplacement(fresh, folder)
          }, replacementMatches: {
            // Setting permissions can fail after the atomic write succeeded.
            (try? read(in: folder)) == fresh
          })
      }
      if replaced { return fresh }
    }
    let before = try read(in: folder)
    guard var record = before ?? initial else { return nil }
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
