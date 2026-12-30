import Foundation
import GameControls
import RecordIO
import Synchronization
#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Preserve a damaged setting before replacing it. Managers and launchers
/// serialize changes to the shared folder with a directory lock.
package enum RecoveredSettings {
  package typealias Notice = @Sendable (String, URL) -> Void
  private static let notify = Mutex<Notice?>(nil)

  private struct Setting: Hashable {
    let support: String
    let record: String
  }

  private struct Cause: Equatable {
    let path: String
    let domain: String
    let code: Int
  }

  private static let failures = Mutex<[Setting: Cause]>([:])
  private final class Action: Sendable {
    enum Outcome { case failure, reset }
    let reported = Mutex<[Setting: Outcome]>([:])
  }
  @TaskLocal private static var action: Action?

  /// A switch may read, validate and write the same preference. Nested work
  /// belongs to that click. Automatic refreshes only report a changed failure.
  package static func withUserAction<T>(_ body: () throws -> T) rethrows -> T {
    if action != nil { return try body() }
    return try $action.withValue(Action(), operation: body)
  }

  fileprivate static func resolved(_ record: String, in support: URL) {
    failures.withLock { $0[Setting(support: support.path, record: record)] = nil }
  }

  private static func report(
    _ message: String, at file: URL, record: String, support: URL, error: (any Error)? = nil
  ) {
    let key = Setting(support: support.path, record: record)
    guard let handler = notify.withLock({ $0 }) else { return }
    if let action {
      let outcome: Action.Outcome = error == nil ? .reset : .failure
      let show = action.reported.withLock { reported in
        // A retry can succeed after a failure in the very same click.
        if let last = reported[key], last == .reset || last == outcome { return false }
        reported[key] = outcome
        return true
      }
      guard show else { return }
    }
    let changed = failures.withLock { previous in
      guard let error else {
        previous[key] = nil
        return true
      }
      // Free space can fluctuate on every read. The cause stays the same.
      let reason = error as NSError
      let cause = Cause(path: file.path, domain: reason.domain, code: reason.code)
      return previous.updateValue(cause, forKey: key) != cause
    }
    if action != nil || changed { handler(message, file) }
  }

  private static let keepCopy =
    " Emulatte manages these copies. Move any copy you want to keep out of Recovered Settings."
  // Removal waits for writers in this process. Launchers have separate locks
  // in memory, so both removal checks still look for copies that arrived late.
  private static let removals = Mutex<[String: Int]>([:])
  static let valueBytes = 64 << 20
  static let folderBytes = 256 << 20
  private static let copiesPerSetting = 4
  static let fileCount = 128
  static let reserve = 1 << 30

  package static func folder(in support: URL) -> URL {
    PlayerData.Support.recovered.inFolder(support)
  }

  package static func beginRemoval(in support: URL) {
    removals.withLock { $0[support.path, default: 0] += 1 }
  }

  package static func endRemoval(in support: URL) {
    removals.withLock {
      if $0[support.path] == 1 { $0[support.path] = nil }
      else { $0[support.path]? -= 1 }
    }
  }

  enum RecoveryError: LocalizedError {
    case space(Int), capacityUnavailable, verification, removing

    var errorDescription: String? {
      switch self {
      case .space(let missing):
        let gb = missing > 999_000_000
        let unit = gb ? 1_000_000_000 : 1_000_000
        let amount = (missing - 1) / unit + 1
        return "Free at least \(amount.formatted()) \(gb ? "GB" : "MB") more to save this setting and leave 1 GiB available."
      case .capacityUnavailable:
        return "Emulatte couldn’t read how much space is free on this Mac. Try again."
      case .verification:
        return "Emulatte couldn’t verify the copy. Check Recovered Settings and try again."
      case .removing:
        return "Emulatte is removing its saved data."
      }
    }
  }

  private static func fileError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }

  package static func onNotice(_ handler: Notice?) {
    notify.withLock { $0 = handler }
  }

  private static func withFolder<T>(in support: URL, _ work: (URL) throws -> T) throws -> T {
    try removals.withLock { active in
      guard active[support.path] == nil else { throw RecoveryError.removing }
      let directory = folder(in: support)
      try PlayerPaths.privateDirectory(support)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard dir >= 0 else { throw fileError() }
      defer { close(dir) }
      var info = stat()
      guard fstat(dir, &info) == 0 else { throw fileError() }
      guard info.st_uid == getuid() else { throw POSIXError(.EPERM) }
      if info.st_mode & 0o777 != 0o700, fchmod(dir, 0o700) != 0 { throw fileError() }
      guard flock(dir, LOCK_EX) == 0 else { throw fileError() }
      return try work(directory)
    }
  }

  /// Tests count copies with this. Some callers must never make one.
  @TaskLocal static var onPreserve: (@Sendable (_ record: String) -> Void)?

  package static func availableBytes(_ folder: URL) throws -> Int {
    let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
    guard let bytes = values.volumeAvailableCapacity else { throw CocoaError(.fileReadUnknown) }
    return bytes
  }

  /// A nil result means the original must not be replaced.
  @discardableResult
  package static func preserve(
    _ value: Any, record: String, message: String, support: URL = PlayerPaths.support,
    available: (URL) throws -> Int = availableBytes,
    write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
  ) -> URL? {
    onPreserve?(record)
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
      let (file, created) = try withFolder(in: support) { directory in
        try save(data, in: directory, record: record, suffix: suffix, available: available, write: write)
      }
      if created {
        report(message + " Your previous settings are in Recovered Settings." + keepCopy,
               at: file, record: record, support: support)
      } else {
        resolved(record, in: support)
      }
      return file
    } catch RecoveryError.removing {
      return nil
    } catch {
      let folder = Self.folder(in: support)
      report(message + " Emulatte couldn’t save a copy. Your original settings are still there. "
             + copyFailure(error), at: FileManager.default.fileExists(atPath: folder.path) ? folder : support,
             record: record, support: support, error: error)
      return nil
    }
  }

  /// A second editor can need a separate draft while both launchers are closing.
  /// List the saved copies without creating a folder or removing old files.
  package struct ControlDrafts: ProfileFiles.DraftRecovery {
    private let support: URL
    package init(in support: URL) { self.support = support }

    package func save(_ data: Data, for package: String) throws {
      let record = "Draft." + package
      try withFolder(in: support) { directory in
        _ = try RecoveredSettings.save(
          data, in: directory, record: record, suffix: "json",
          available: availableBytes, write: { try $0.write(contentsOf: $1) })
      }
      resolved(record, in: support)
    }

    package func copies(for package: String) -> [ProfileFiles.RecoveredDraft] {
      let directory = folder(in: support)
      var info = stat()
      guard ProfileStore.isPackageName(package), lstat(directory.path, &info) == 0,
        info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
        let files = try? FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil) else { return [] }
      let key = rotationKey("Draft." + package)
      let prefix = key + "-"
      let drafts = files.compactMap { url -> Copy? in
        guard url.lastPathComponent.hasPrefix(prefix), let info = managed(url) else { return nil }
        return Copy(url: url, info: info, record: key)
      }
      return drafts.sorted(by: Copy.older).reversed().map { copy in
        let order = copy.rotationOrder
        let seconds = TimeInterval(order.0) + TimeInterval(order.1) / 1_000_000_000
        return (copy.url, Date(timeIntervalSince1970: seconds), ProfileStore.FileVersion(copy.info))
      }
    }

    package func checkExport(to url: URL) throws {
      // Reserve the recovery filename format in this folder, including
      // case variants and copies belonging to other apps.
      guard copyKey(url.lastPathComponent.lowercased()) != nil else { return }
      try ProfileStore.checkExportFolder(of: url, outside: [folder(in: support)])
    }

    package func failed(_ error: any Error, for package: String) {
      let reason = (error as? ProfileError)?.errorDescription ?? copyFailure(error)
      report("Emulatte couldn’t keep your unsaved game controls. " + reason,
             at: support, record: "Draft." + package, support: support, error: error)
    }
  }

  static func copyFailure(_ error: any Error) -> String {
    if let reason = error as? RecoveryError, let message = reason.errorDescription { return message }
    var cause: NSError? = error as NSError
    while let current = cause {
      if (current.domain == NSPOSIXErrorDomain && current.code == Int(ENOSPC))
        || (current.domain == NSCocoaErrorDomain && current.code == NSFileWriteOutOfSpaceError)
      {
        return "This Mac’s disk is full. Free up space and try again."
      }
      cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return "Check the folder’s permissions in Finder and try again."
  }

  private static let compactControls = "Controls.~"
  private static let compactDraft = "Draft.~"
  private static let tokenLength = 64

  // A JSON name can fit when its plist counterpart doesn't. Both must rotate together.
  private static func rotationKey(_ record: String) -> String {
    let draft = record.hasPrefix("Draft.")
    let tail = draft ? "-.json" : "-.plist"
    guard draft || record.hasPrefix("Controls."),
      record.utf8.count + tokenLength + tail.utf8.count > NAME_MAX else { return record }
    // FNV-1a includes the full package and stays stable across launches.
    var hash: UInt128 = 0x6c62_272e_07bb_0142_62b8_2175_6295_c58d
    for byte in record.utf8 {
      hash = (hash ^ UInt128(byte)) &* 0x0000_0000_0100_0000_0000_0000_0000_013b
    }
    let hex = String(hash, radix: 16)
    let prefix = draft ? compactDraft : compactControls
    return prefix + String(repeating: "0", count: 32 - hex.count) + hex
  }

  private static func copyKey(_ name: String) -> String? {
    guard name.hasSuffix(".json") || name.hasSuffix(".plist") else { return nil }
    let stem = (name as NSString).deletingPathExtension
    guard let separator = stem.lastIndex(of: "-") else { return nil }
    let token = stem[stem.index(after: separator)...]
    guard token.utf8.count == tokenLength,
      token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
    return String(stem[..<separator])
  }

  static func owns(_ name: String) -> Bool {
    if name.first == "." { return UUID(uuidString: String(name.dropFirst())) != nil }
    guard let key = copyKey(name) else { return false }
    if key.hasPrefix("Draft.") && !name.hasSuffix(".json") { return false }
    if key.hasPrefix(compactControls) || key.hasPrefix(compactDraft) {
      let digest = key.dropFirst(key.hasPrefix(compactDraft) ? compactDraft.count : compactControls.count)
      return digest.utf8.count == 32
        && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    return knownRecord(key)
  }

  private static func knownRecord(_ key: String) -> Bool {
    let known = ["runtimeConfiguration", "testRuntimeConfiguration", "launcherApps",
                 LocationChoiceStore.key, HostStateStore.key, InstancePreferences.clipboard,
                 InstancePreferences.notifications]
    if known.contains(key) || key == "Session" { return true }
    if key.hasPrefix("Window-") || key.hasPrefix("Placement-") {
      let id = String(key.drop(while: { $0 != "-" }).dropFirst())
      return id == PlayerPaths.identifier || PlayerData.isLauncherID(id)
    }
    if key.hasPrefix("Controls.") {
      return ProfileStore.isPackageName(String(key.dropFirst("Controls.".count)))
    }
    if key.hasPrefix("Draft.") {
      return ProfileStore.isPackageName(String(key.dropFirst("Draft.".count)))
    }
    let parts = key.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count == 2, ["Instance", "androidOutput"].contains(parts[0]) {
      return UUID(uuidString: String(parts[1])) != nil
    }
    return parts.count == 3 && parts[0] == "accessibilitySharing"
      && (parts[1] == "attached" || UUID(uuidString: String(parts[1])) != nil)
      && UUID(uuidString: String(parts[2])) != nil
  }

  private struct ReplacementFailure: Error {
    let cause: any Error
  }

  /// Called only by a writer about to replace a record. Inventory and
  /// diagnostic reads must never move a file or manufacture a fresh record.
  @discardableResult
  package static func moveLargeFile(
    _ file: URL, record: String, support: URL, reportFailure: Bool = true,
    replace: () throws -> Void = {}, replacementMatches: () -> Bool = { false },
    updateAttributes: (URL) throws -> Void = { target in
      // Rotation orders copies by recovery date. A rename keeps the source date.
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600, .modificationDate: Date()], ofItemAtPath: target.path)
    }
  ) throws -> Bool {
    var warning = ""
    do {
      var original = stat()
      guard lstat(file.path, &original) == 0 else {
        if errno == ENOENT {
          resolved(record, in: support)
          return false
        }
        throw fileError()
      }
      let limit = record.hasPrefix("Controls.") ? ControlLimits.fileBytes : valueBytes
      guard original.st_size > limit else {
        resolved(record, in: support)
        return false
      }
      guard original.st_mode & S_IFMT == S_IFREG, original.st_uid == getuid(),
        original.st_nlink == 1 else { throw POSIXError(.EPERM) }
      let moved = try withFolder(in: support) { directory in
        let (target, key) = try destination(directory, record: record, suffix: "json")
        let previous = try copies(in: directory)
        let parent = file.deletingLastPathComponent()
        var folder = stat()
        guard lstat(parent.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR else {
          throw RecoveryError.verification
        }
        var current = stat()
        guard lstat(file.path, &current) == 0, current.st_dev == original.st_dev,
          current.st_ino == original.st_ino, current.st_nlink == 1,
          current.st_size == original.st_size else { throw RecoveryError.verification }
        // FileManager.moveItem may copy across volumes. Never fall back to a copy.
        #if canImport(Darwin)
          guard renamex_np(file.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw fileError() }
        #else
          guard rename(file.path, target.path) == 0 else { throw fileError() }
        #endif
        // A crash between the rename and the replacement leaves no Instance.json.
        // The next start uses defaults without a notice. Rollback covers thrown errors only.
        // Keep the recovery folder locked until the new record is in place.
        // A failed save must neither prune older copies nor announce a reset.
        do {
          try replace()
        } catch {
          let sameFolder = lstat(parent.path, &current) == 0 && current.st_dev == folder.st_dev
            && current.st_ino == folder.st_ino
          guard sameFolder, lstat(target.path, &current) == 0,
            current.st_dev == original.st_dev, current.st_ino == original.st_ino,
            current.st_nlink == 1, InstanceRecord.renameExclusively(target, file)
          else {
            let result = sameFolder && replacementMatches()
              ? "Emulatte saved the new Instance.json. " + instanceReset + " The previous file is in Recovered Settings."
              : "Emulatte couldn’t restore \(file.lastPathComponent). Check Recovered Settings before trying again."
            throw ReplacementFailure(cause: PlayerError(
              result + " In Finder, choose Go > Go to Folder… and enter this path.\n\n\(directory.path)"))
          }
          throw ReplacementFailure(cause: error)
        }
        do {
          try updateAttributes(target)
        } catch {
          warning = " Emulatte couldn’t update the copy’s date or permissions. Check the copy in Finder."
        }
        let bytes = original.st_size > valueBytes ? 0 : Int(original.st_size)
        prune(previous, record: key, adding: bytes)
        return target
      }
      report(moveMessage(for: file) + warning + keepCopy, at: moved, record: record, support: support)
      return true
    } catch let failure as ReplacementFailure {
      throw failure.cause
    } catch {
      let message = "Emulatte couldn’t move \(file.path) to Recovered Settings. " + moveReason(error)
      if reportFailure {
        report(message, at: file, record: record, support: support, error: error)
      }
      throw PlayerError(message)
    }
  }

  private static let instanceReset =
    "Emulatte renamed this instance “Android” and reset its other settings and release details. Your Android apps and data are still there."

  static func moveMessage(for file: URL) -> String {
    var message = "Emulatte moved \(file.lastPathComponent) to Recovered Settings because it was too large to read."
    if file.lastPathComponent == InstanceRecord.fileName {
      message += " " + instanceReset
    }
    return message
  }

  static func moveReason(_ error: any Error) -> String {
    if (error as? POSIXError)?.code == .EXDEV {
      return "The file and Recovered Settings are on different volumes. Move the file to a safe place on its own volume, then try again."
    }
    return copyFailure(error)
  }

  /// The name alone cannot authorize deletion. Recheck the file at removal too.
  static func managed(_ url: URL) -> stat? {
    var info = stat()
    guard owns(url.lastPathComponent), lstat(url.path, &info) == 0,
      info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
      info.st_mode & 0o777 == 0o600, info.st_nlink == 1 else { return nil }
    return info
  }

  struct Copy {
    let url: URL
    let info: stat
    // A rename updates change time even if setting the new date fails.
    var rotationOrder: (Int, Int, Int, Int, Int) {
      #if canImport(Darwin)
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
      #else
        let modified = info.st_mtim
        let changed = info.st_ctim
      #endif
      let m = (modified.tv_sec, modified.tv_nsec)
      let c = (changed.tv_sec, changed.tv_nsec)
      let later = c > m ? c : m
      // On a coarse clock, keep a moved record ahead of smaller copies
      // from the same tick. Otherwise the modification date breaks ties.
      return (later.0, later.1, info.st_size > valueBytes ? 1 : 0, m.0, m.1)
    }
    let record: String

    // Large preferences and renamed records count as files only.
    var bytes: Int { info.st_size > valueBytes ? 0 : Int(info.st_size) }

    /// Set by Locked in Finder. A file can also resist deletion for reasons
    /// that only show when we try.
    var isLocked: Bool {
      #if canImport(Darwin)
        info.st_flags & UInt32(UF_IMMUTABLE) != 0
      #else
        false
      #endif
    }

    static func older(_ a: Copy, _ b: Copy) -> Bool {
      let lhs = a.rotationOrder
      let rhs = b.rotationOrder
      if lhs != rhs { return lhs < rhs }
      return a.url.lastPathComponent < b.url.lastPathComponent
    }

    fileprivate func remove() -> Bool {
      guard let current = managed(url), current.st_dev == info.st_dev,
        current.st_ino == info.st_ino else { return false }
      return unlink(url.path) == 0
    }
  }

  private static func copies(in directory: URL) throws -> [Copy] {
    let files = FileManager.default
    let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    // A crash between link and unlink can leave two names for one completed copy.
    for url in entries where url.lastPathComponent.hasPrefix(".") && owns(url.lastPathComponent) {
      var info = stat()
      if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == getuid(), info.st_mode & 0o777 == 0o600 {
        _ = unlink(url.path)
      }
    }
    return entries.compactMap { url -> Copy? in
      let name = url.lastPathComponent
      guard !name.hasPrefix("."), let info = managed(url),
        let separator = name.lastIndex(of: "-") else { return nil }
      return Copy(url: url, info: info, record: rotationKey(String(name[..<separator])))
    }
  }

  /// The new copy counts toward the budgets but is never a deletion candidate.
  static func prune(
    _ copies: [Copy], record: String, adding bytes: Int,
    delete: (Copy) -> Bool = { $0.remove() }, locked: (Copy) -> Bool = { $0.isLocked }
  ) {
    var remaining = copies.sorted(by: Copy.older)
    var failed = Set(copies.filter(locked).map(\.url))
    planning: while true {
      let plan = removalPlan(remaining, record: record, adding: bytes, failed: failed)
      for copy in plan.needed() {
        guard delete(copy) else {
          // Plan again from the files that are left, with this one in place.
          failed.insert(copy.url)
          continue planning
        }
        remaining.removeAll { $0.url == copy.url }
      }
      return
    }
  }

  struct RemovalPlan {
    let copies: [Copy]
    let counts: [String: Int]
    let count: Int
    let total: Int

    /// Put back only copies from the plan. Help settings with none left,
    /// then those with one, then any. Prefer newer copies within each pass.
    func needed() -> [Copy] {
      guard count < fileCount, total <= folderBytes else { return copies }
      let newest = copies.sorted { Copy.older($1, $0) }
      var kept = counts
      var room = folderBytes - total
      var spared: Set<URL> = []
      for most in [0, 1, copiesPerSetting - 1] {
        for copy in newest {
          guard count + spared.count < fileCount else { break }
          guard kept[copy.record, default: 0] <= most,
            copy.bytes <= room, spared.insert(copy.url).inserted else { continue }
          kept[copy.record, default: 0] += 1
          room -= copy.bytes
        }
      }
      return copies.filter { !spared.contains($0.url) }
    }
  }

  /// Simulate the original oldest-first and byte choices without touching files.
  /// The input is in rotation order. A failed deletion never frees a slot or bytes.
  static func removalPlan(
    _ previous: [Copy], record: String, adding bytes: Int, failed: Set<URL> = []
  ) -> RemovalPlan {
    var counts = [record: 1]
    for copy in previous { counts[copy.record, default: 0] += 1 }
    var count = previous.count + 1
    var total = previous.reduce(bytes) { $0 + $1.bytes }
    // Locked files can keep the folder too big whatever else goes. Then
    // leave the rest alone unless there are too many files.
    let removable = previous.reduce(0) { failed.contains($1.url) ? $0 : $0 + $1.bytes }
    let canFit = total - removable <= folderBytes
    var attempted = failed
    var planned: [Copy] = []
    func remove(_ copy: Copy) {
      guard attempted.insert(copy.url).inserted else { return }
      planned.append(copy)
      counts[copy.record, default: 0] -= 1
      count -= 1
      total -= copy.bytes
    }
    for copy in previous where copy.record == record {
      guard counts[record, default: 0] > copiesPerSetting else { break }
      remove(copy)
    }

    // When both limits are exceeded, bytes decide first. Each removal also
    // lowers the count. Stable sorting keeps the oldest first for equal sizes.
    let largestFirst = canFit && total > folderBytes
      ? previous.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes } : []
    // Try to keep two copies per setting. Give up singletons last.
    for floor in [2, 1, 0] {
      func eligible(_ copy: Copy) -> Bool {
        counts[copy.record, default: 0] > floor && !attempted.contains(copy.url)
      }

      for copy in largestFirst {
        let excess = total - folderBytes
        guard excess > 0 else { break }
        guard eligible(copy) else { continue }
        if copy.bytes < excess {
          // No single copy can do it. Free the most bytes with this removal.
          remove(copy)
        } else {
          // Prefer the oldest copy that finishes the job. If all such copies
          // are locked, the next eligible one will be smaller than the excess.
          for old in previous where old.bytes >= excess && eligible(old) {
            remove(old)
            if total <= folderBytes { break }
          }
        }
      }
      for copy in previous {
        guard count > fileCount else { break }
        if eligible(copy) { remove(copy) }
      }
      if count <= fileCount && total <= folderBytes { break }
    }
    return RemovalPlan(copies: planned, counts: counts, count: count, total: total)
  }

  private static func destination(_ directory: URL, record: String, suffix: String) throws -> (URL, String) {
    guard !record.contains("/"), !record.utf8.contains(0), knownRecord(record),
      !record.hasPrefix("Draft.") || suffix == "json" else {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    let token = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
    let tail = "-" + token + "." + suffix
    let key = rotationKey(record)
    let stem = record.utf8.count + tail.utf8.count <= NAME_MAX ? record : key
    return (directory.appending(component: stem + tail), key)
  }

  private static func matches(_ url: URL, data: Data) throws -> Bool {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw fileError() }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size == data.count else { return false }
    var left = data[...]
    while !left.isEmpty {
      guard let part = try file.read(upToCount: min(RecordFile.small, left.count)),
        !part.isEmpty, left.prefix(part.count) == part else { return false }
      left = left.dropFirst(part.count)
    }
    return try file.read(upToCount: 1)?.isEmpty ?? true
  }

  private static func save(
    _ data: Data, in directory: URL, record: String, suffix: String, available: (URL) throws -> Int,
    write: (FileHandle, Data) throws -> Void
  ) throws -> (URL, Bool) {
    let (url, key) = try destination(directory, record: record, suffix: suffix)
    let previous = try copies(in: directory)
    let candidates = previous.filter {
      $0.record == key && $0.url.pathExtension == suffix && $0.info.st_size == data.count
    }
    for old in candidates.sorted(by: Copy.older) {
      if (try? matches(old.url, data: data)) == true { return (old.url, false) }
    }
    if data.count > valueBytes {
      guard let free = try? available(directory) else { throw RecoveryError.capacityUnavailable }
      let missing = data.count - max(0, free) + reserve
      if missing > 0 { throw RecoveryError.space(missing) }
    }
    let temporary = directory.appending(component: "." + UUID().uuidString)
    let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw fileError() }
    defer { _ = unlink(temporary.path) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try write(handle, data)
    try handle.synchronize()
    try handle.close()
    guard try matches(temporary, data: data) else { throw RecoveryError.verification }
    guard link(temporary.path, url.path) == 0 else { throw fileError() }
    prune(previous, record: key, adding: data.count > valueBytes ? 0 : data.count)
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
    guard let raw = defaults.object(forKey: key) else {
      RecoveredSettings.resolved(key, in: support)
      return .missing
    }
    if let value = try? decode(raw) {
      RecoveredSettings.resolved(key, in: support)
      return .valid(value)
    }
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
                                     support: URL = PlayerPaths.support) -> Self {
    .json(key, defaults: defaults,
          message: "Emulatte couldn’t read the launcher list. Start an Android instance to rebuild its list. Older launchers may remain in ~/Applications/Emulatte in your home folder.",
          bytes: 32 << 20, values: 131_074, associations: 65_536, support: support)
  }

  package static func ledgerData(_ value: Value) throws -> Data {
    let data = try JSONEncoder().encode(value)
    guard data.count <= 32 << 20 else { throw JSONScan.Failure.tooLarge }
    try JSONScan.read(data, maxValues: 131_074, maxAssociations: 65_536)
    return data
  }

  /// Only looks. A damaged ledger is nil here, and no copy of it is made.
  package static func readableLedger(_ key: String, defaults: UserDefaults = .standard) -> Value? {
    defaults.data(forKey: key).flatMap {
      try? CheckedJSON($0, bytes: 32 << 20, values: 131_074, maxAssociations: 65_536).decode(Value.self)
    }
  }
}

extension SavedRecord where Value: Codable & Equatable {
  /// Changes a readable ledger without ever touching the disk. Nothing is written
  /// if that changes nothing, or if somebody else saved or damaged it meanwhile.
  /// Throws if the result is too large.
  package static func updateReadableLedger(
    _ key: String, defaults: UserDefaults = .standard, _ change: (inout Value) -> Void
  ) throws {
    guard let original = readableLedger(key, defaults: defaults) else { return }
    var updated = original
    change(&updated)
    guard updated != original else { return }
    let data = try ledgerData(updated)
    guard readableLedger(key, defaults: defaults) == original else { return }
    defaults.set(data, forKey: key)
  }
}
