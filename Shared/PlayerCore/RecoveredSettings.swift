import Foundation
import RecordIO
import Synchronization
#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Preserve a damaged preference before replacing it. Only the manager writes
/// these preferences. A refusal to save a backup leaves the old value in place.
package enum RecoveredSettings {
  package typealias Notice = @Sendable (String, URL?) -> Void
  private static let notify = Mutex<Notice?>(nil)
  private static let failures = Mutex<Set<String>>([])
  private static let lock = NSLock()
  @TaskLocal static var removingData = false
  static let valueBytes = 64 << 20
  static let folderBytes = 256 << 20
  static let fileCount = 128

  private enum RecoveryError: LocalizedError {
    case valueTooLarge, folderFull, verification

    var errorDescription: String? {
      switch self {
      case .valueTooLarge:
        "The setting is too large to copy. Keep a backup of your preferences before resetting them."
      case .folderFull:
        "Recovered Settings is full. Move some copies to another folder and try again."
      case .verification:
        "Emulatte couldn’t verify the copy. Check Recovered Settings and try again."
      }
    }
  }

  private static func fileError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }

  package static func onNotice(_ handler: @escaping Notice) {
    notify.withLock { $0 = handler }
  }

  /// A nil result means the original must not be replaced.
  @discardableResult
  package static func preserve(
    _ value: Any, record: String, message: String, support: URL = PlayerPaths.support
  ) -> URL? {
    guard !removingData else { return nil }
    let directory = PlayerData.Support.recovered.inFolder(support)
    let handler = notify.withLock { $0 }
    do {
      let data: Data
      let suffix: String
      if let bytes = value as? Data {
        data = bytes
        suffix = "json"
      } else {
        data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        suffix = "plist"
      }
      guard data.count <= valueBytes else { throw RecoveryError.valueTooLarge }
      let (file, created) = try lock.withLock {
        try save(data, in: directory, record: record, suffix: suffix)
      }
      if created { handler?(message + " Your previous settings are in Recovered Settings.", file) }
      return file
    } catch {
      if failures.withLock({ $0.insert(record).inserted }) {
        handler?(message + " Emulatte couldn’t save a copy. Your original settings are still there. "
                 + error.localizedDescription, nil)
      }
      return nil
    }
  }

  static func owns(_ name: String) -> Bool {
    if name.first == "." { return UUID(uuidString: String(name.dropFirst())) != nil }
    guard name.hasSuffix(".json") || name.hasSuffix(".plist") else { return false }
    let stem = (name as NSString).deletingPathExtension
    guard let separator = stem.lastIndex(of: "-") else { return false }
    let token = stem[stem.index(after: separator)...]
    guard token.count == 64, token.allSatisfy(\.isHexDigit) else { return false }
    let key = String(stem[..<separator])
    let known = ["runtimeConfiguration", "testRuntimeConfiguration", "launcherApps",
                 LocationChoiceStore.key, HostStateStore.key, InstancePreferences.clipboard,
                 InstancePreferences.notifications]
    if known.contains(key) { return true }
    let parts = key.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 3 && parts[0] == "accessibilitySharing"
      && (parts[1] == "attached" || UUID(uuidString: String(parts[1])) != nil)
      && UUID(uuidString: String(parts[2])) != nil
  }

  private static func save(_ data: Data, in directory: URL, record: String, suffix: String) throws
    -> (URL, Bool)
  {
    guard !record.isEmpty, !record.contains("/"), !record.utf8.contains(0) else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    try PlayerPaths.privateDirectory(directory.deletingLastPathComponent())
    try PlayerPaths.privateDirectory(directory)
    // Two managers can read preferences before either claims the launcher lock.
    let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard dir >= 0 else { throw fileError() }
    defer { close(dir) }
    guard flock(dir, LOCK_EX) == 0 else { throw fileError() }
    let files = FileManager.default
    let prefix = record + "-"
    var existing: URL?
    var previous: [(URL, Date)] = []
    var remaining = folderBytes
    var count = 0
    let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    // A crash between link and unlink can leave two names for one completed copy.
    for url in entries {
      let name = url.lastPathComponent
      guard name.first == ".", UUID(uuidString: String(name.dropFirst())) != nil else { continue }
      var info = stat()
      if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == getuid(), info.st_mode & 0o777 == 0o600 {
        _ = unlink(url.path)
      }
    }
    for url in entries {
      var info = stat()
      guard lstat(url.path, &info) == 0 else {
        if errno == ENOENT { continue }
        throw fileError()
      }
      count += 1
      remaining -= min(remaining, Int(info.st_size))
      let stem = url.deletingPathExtension().lastPathComponent
      guard stem.hasPrefix(prefix), ["json", "plist"].contains(url.pathExtension) else { continue }
      let token = stem.dropFirst(prefix.count)
      guard token.count == 64, token.allSatisfy(\.isHexDigit),
        info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
        info.st_nlink == 1, info.st_mode & 0o777 == 0o600
      else { continue }
      if url.pathExtension == suffix, info.st_size == data.count {
        guard let bytes = try? RecordFile.read(url, limit: data.count) else { continue }
        if bytes == data {
          existing = url
          continue
        }
      }
      guard let attributes = try? files.attributesOfItem(atPath: url.path) else { continue }
      previous.append((url, attributes[.modificationDate] as? Date ?? .distantPast))
    }
    func prune() throws {
      for (old, _) in previous.sorted(by: { $0.1 > $1.1 }).dropFirst(3) {
        try files.removeItem(at: old)
      }
    }
    if let existing {
      try prune()
      return (existing, false)
    }
    guard count < fileCount, data.count <= remaining else { throw RecoveryError.folderFull }
    // A damaged or linked copy must not reserve this content's name forever.
    // Deduplication uses the actual bytes above, independent of the filename.
    let token = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
    let url = directory.appending(component: prefix + token + "." + suffix)
    let temporary = directory.appending(component: "." + UUID().uuidString)
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw fileError() }
    defer { _ = unlink(temporary.path) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.synchronize()
    try handle.close()
    guard try RecordFile.read(temporary, limit: data.count) == data else {
      throw RecoveryError.verification
    }
    guard link(temporary.path, url.path) == 0 else { throw fileError() }
    try prune()
    return (url, true)
  }
}

/// A failed read and an absent preference must remain distinguishable at save time.
package enum SavedRecord<Value> {
  case missing
  case valid(Value)
  case damaged(preserved: Bool)

  package var value: Value? {
    if case .valid(let value) = self { return value }
    return nil
  }

  package var canReplace: Bool {
    if case .damaged(false) = self { return false }
    return true
  }

  package static func read(
    _ key: String, defaults: UserDefaults, message: String, support: URL = PlayerPaths.support,
    decode: (Any) throws -> Value?
  ) -> Self {
    guard let raw = defaults.object(forKey: key) else { return .missing }
    if let value = try? decode(raw) { return .valid(value) }
    let backup = RecoveredSettings.preserve(raw, record: key, message: message, support: support)
    return .damaged(preserved: backup != nil)
  }
}

extension SavedRecord where Value: Decodable {
  package static func json(
    _ key: String, defaults: UserDefaults, message: String, bytes: Int, keys: Int = .max,
    values: Int = 4_096, associations: Int = .max, support: URL = PlayerPaths.support
  ) -> Self {
    read(key, defaults: defaults, message: message, support: support) { raw in
      guard let data = raw as? Data else { return nil }
      return try CheckedJSON(data, bytes: bytes, values: values, maxKeys: keys,
                             maxAssociations: associations).decode(Value.self)
    }
  }
}

extension SavedRecord where Value: Codable {
  package static func launcherLedger(_ key: String, defaults: UserDefaults = .standard,
                                     support: URL = PlayerPaths.support, requiresAttached: Bool = false) -> Self {
    let attached = requiresAttached ? " Connect to Running engine too." : ""
    return .json(key, defaults: defaults,
          message: "Emulatte couldn’t read the launcher list. Start each available Android instance to rebuild it."
            + attached + " Older launchers may remain in ~/Applications/Emulatte.",
          bytes: 32 << 20, values: 131_074, associations: 65_536, support: support)
  }

  package static func ledgerData(_ value: Value) throws -> Data {
    let data = try JSONEncoder().encode(value)
    guard data.count <= 32 << 20 else { throw JSONScan.Failure.tooLarge }
    try JSONScan.read(data, maxValues: 131_074, maxAssociations: 65_536)
    return data
  }
}
