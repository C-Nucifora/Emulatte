import Foundation
import RecordIO
import Synchronization
#if canImport(Darwin)
  import CryptoKit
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

  package static func onNotice(_ handler: @escaping Notice) {
    notify.withLock { $0 = handler }
  }

  /// A nil result means the original must not be replaced.
  @discardableResult
  package static func preserve(
    _ value: Any, record: String, message: String, support: URL = PlayerPaths.support
  ) -> URL? {
    let directory = support.appending(path: "Recovered Settings", directoryHint: .isDirectory)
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
      let (file, created) = try lock.withLock {
        try save(data, in: directory, record: record, suffix: suffix)
      }
      if created { handler?(message + " Your previous settings are in Recovered Settings.", file) }
      return file
    } catch {
      if failures.withLock({ $0.insert(record).inserted }) {
        handler?(message + " Emulatte couldn’t save a copy. Your original settings are still there. Check available space and try again.", nil)
      }
      return nil
    }
  }

  private static func save(_ data: Data, in directory: URL, record: String, suffix: String) throws
    -> (URL, Bool)
  {
    guard !record.isEmpty, !record.contains("/"), !record.utf8.contains(0) else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    try PlayerPaths.privateDirectory(directory.deletingLastPathComponent())
    try PlayerPaths.privateDirectory(directory)
    let files = FileManager.default
    let prefix = record + "-"
    var existing: URL?
    var previous: [(URL, Date)] = []
    for url in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
      let stem = url.deletingPathExtension().lastPathComponent
      guard stem.hasPrefix(prefix), ["json", "plist"].contains(url.pathExtension) else { continue }
      let token = stem.dropFirst(prefix.count)
      guard token.count == 64, token.allSatisfy(\.isHexDigit) else { continue }
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o777 == 0o600
      else { throw CocoaError(.fileReadNoPermission) }
      if url.pathExtension == suffix, info.st_size == data.count,
        try RecordFile.read(url, limit: data.count) == data
      {
        existing = url
        continue
      }
      let attributes = try files.attributesOfItem(atPath: url.path)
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
    #if canImport(CryptoKit)
      let token = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    #else
      // Portable tests compare the bytes above. Linux has no CryptoKit.
      let token = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
    #endif
    let url = directory.appending(component: prefix + token + "." + suffix)
    let temporary = directory.appending(component: "." + UUID().uuidString)
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { _ = unlink(temporary.path) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.synchronize()
    try handle.close()
    guard try RecordFile.read(temporary, limit: data.count) == data, link(temporary.path, url.path) == 0
    else { throw CocoaError(.fileWriteUnknown) }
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
      guard let data = raw as? Data, data.count <= bytes else { return nil }
      try JSONScan.read(data, maxValues: values, maxKeys: keys, maxAssociations: associations)
      return try JSONDecoder().decode(Value.self, from: data)
    }
  }
}

extension SavedRecord where Value: Codable {
  package static func launcherLedger(_ key: String, defaults: UserDefaults = .standard,
                                     support: URL = PlayerPaths.support) -> Self {
    .json(key, defaults: defaults,
          message: "Emulatte couldn’t read which Android apps own these launchers. It won’t remove launchers while that information is missing.",
          bytes: 32 << 20, values: 131_074, associations: 65_536, support: support)
  }

  package static func ledgerData(_ value: Value) throws -> Data {
    let data = try JSONEncoder().encode(value)
    guard data.count <= 32 << 20 else { throw JSONScan.Failure.tooLarge }
    try JSONScan.read(data, maxValues: 131_074, maxAssociations: 65_536)
    return data
  }
}
