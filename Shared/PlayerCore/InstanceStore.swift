import AppLaunchers

#if canImport(Darwin)
  import Darwin
  import FileLocks
#else
  import Glibc
#endif
import Foundation
import Synchronization

/// Names an instance by its folder. The name stays the same through every update.
public struct InstanceSelection: Codable, Equatable, Sendable {
  public let id: UUID

  public init(id: UUID) {
    self.id = id
  }

  public var folder: URL { InstanceStore(support: PlayerPaths.support).directory(id) }
}

/// Keep the directory open while a question is on screen. A restored folder
/// can have the same path, UUID and record, but it can't reuse this inode.
package final class InstanceFolder: Sendable {
  private let url: URL
  private let descriptor: Int32
  private static let changed = PlayerError(
    "Emulatte couldn’t confirm this is the same Android folder. Click Show in Finder to check it before trying again.")

  package init(_ folder: URL, allowMissing: Bool = false) throws {
    let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 || (allowMissing && errno == ENOENT) else { throw Self.changed }
    url = folder
    descriptor = fd
  }

  deinit { if descriptor >= 0 { close(descriptor) } }

  fileprivate func stillPresent() throws -> Bool {
    var held = stat(), current = stat()
    guard lstat(url.path, &current) == 0 else {
      if errno == ENOENT { return false }
      throw Self.changed
    }
    guard descriptor >= 0, fstat(descriptor, &held) == 0, current.st_mode & S_IFMT == S_IFDIR,
      current.st_dev == held.st_dev, current.st_ino == held.st_ino
    else { throw Self.changed }
    return true
  }

  package func check(_ folder: URL) throws {
    guard url.path == folder.path, try stillPresent() else { throw Self.changed }
  }
}

/// The app owns this lock. Only the engine takes vm.lock on macOS.
final class InstanceLock: Sendable {
  static let fileName = "Instance.lock"
  let directory: InstanceFolder
  private let descriptor: Int32
  private let held = Mutex(true)

  init(folder: URL, checking expected: InstanceFolder? = nil) throws {
    // Opening the lock can create a file. Check before that and again under lock.
    try expected?.check(folder)
    try InstanceStore.checkFolder(folder)
    directory = try expected ?? InstanceFolder(folder)
    let path = folder.appending(path: Self.fileName).path
    let failed = PlayerError(
      "Emulatte couldn't lock this Android instance. Show its folder in the Finder and check its permissions.")
    #if canImport(Darwin)
      let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
    #else
      let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    #endif
    guard fd >= 0 else { throw failed }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      info.st_uid == getuid()
    else {
      close(fd)
      throw failed
    }
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      let code = errno
      if code == EINTR { continue }
      close(fd)
      guard code == EWOULDBLOCK else { throw failed }
      throw PlayerError(
        "This Android instance is in use. Stop Android or wait for the update to finish, then try again.")
    }
    descriptor = fd
    try directory.check(folder)
  }

  /// Cancelled connection tasks can keep a copy of a plan after the engine
  /// exits. A restart or a revert must be able to take the lock right away.
  func unlock() {
    held.withLock { held in
      guard held else { return }
      held = false
      while flock(descriptor, LOCK_UN) != 0 && errno == EINTR {}
    }
  }

  var isHeld: Bool { held.withLock { $0 } }

  /// Only the record write needs to finish before unlock. A slow state query
  /// can finish later, but its answer must no longer change the record.
  func whileHeld(_ write: () throws -> Void) rethrows {
    try held.withLock { if $0 { try write() } }
  }

  deinit {
    unlock()
    close(descriptor)
  }
}

/// Keep the original ID separate from the path of each copy. The timestamp
/// records local wall time. Validate it without applying today's time zone.
private struct InstanceFolderName {
  let id: UUID
  let setAside: String?
  let canRemove: Bool

  static func formatter() -> DateFormatter {
    let date = DateFormatter()
    date.locale = Locale(identifier: "en_US_POSIX")
    date.dateFormat = "yyyy-MM-dd HH.mm.ss"
    return date
  }

  init?(_ name: String) {
    let marker = name.range(of: InstanceStore.setAsideMark)
    let prefix = String(name[..<(marker?.lowerBound ?? name.endIndex)])
    guard let id = UUID(uuidString: prefix) else { return nil }
    self.id = id
    guard let marker else {
      setAside = nil
      canRemove = true
      return
    }
    // Finder localises copy names. List every suffix, but only move the
    // exact name Emulatte writes, including the original uppercase ID.
    let suffix = String(name[marker.upperBound...])
    setAside = suffix
    // Keep combining characters and other non-ASCII input out of the date
    // parser. A character count alone can include marks on the last digit.
    guard prefix == id.uuidString, suffix.utf8.count == 19, suffix.utf8.allSatisfy({ $0 < 128 }) else {
      canRemove = false
      return
    }
    let date = Self.formatter()
    date.timeZone = TimeZone(secondsFromGMT: 0)
    canRemove = date.date(from: suffix).map { date.string(from: $0) } == suffix
  }
}

/// One folder under `Instances`, in use or set aside.
public struct InstanceEntry: Equatable, Sendable, Identifiable {
  public let folder: URL
  /// Nil for a folder that was set aside. Nothing starts from one.
  public var instance: UUID? { setAside == nil ? originalID : nil }
  package let originalID: UUID
  /// Nil if the folder has no record that this app can read, as with an
  /// instance from before the `disks-<n>` layout.
  public var record: InstanceRecord? {
    guard case .record(let value) = contents else { return nil }
    return value
  }
  let contents: InstanceRecord.Contents?
  let recordFile: InstanceRecord.FileState
  package let folderCreated: Date?

  package var detail: String? {
    if let record { return record.waiting?.version ?? record.release?.version }
    if contents == .newer { return "Needs a newer Emulatte" }
    if recordFile == .setAside { return "Settings set aside" }
    return "Details unavailable"
  }

  package var recoveryAdvice: String? {
    setAside == nil && recordFile == .setAside ? InstanceText.recordSetAside : nil
  }

  var needsRecordSetAside: Bool {
    if case .present = recordFile { return record == nil }
    return false
  }

  func checkRemovalRecord() throws {
    guard canRemove else { throw PlayerError(InstanceText.changedInstance) }
    guard recordFile != .unsafe else { throw PlayerError(InstanceText.unsafeRecord) }
    // Readable records can be rewritten atomically without changing their
    // contents, including when restoring settings after a failed move.
    let current = InstanceRecord.FileState.inspect(folder)
    guard stillPresent(), record != nil || current == recordFile,
      (try? InstanceRecord.contents(in: folder, state: current, expectedID: originalID)) == contents
    else { throw PlayerError(InstanceText.changedInstance) }
    if needsRecordSetAside {
      var info = stat()
      guard lstat(folder.appending(path: InstanceRecord.setAsideName).path, &info) != 0,
        errno == ENOENT else { throw PlayerError(InstanceText.recordConflict) }
    }
  }

  /// Everything after the marker, including any text Finder added.
  public let setAside: String?
  package let canRemove: Bool
  fileprivate let device: dev_t
  fileprivate let inode: ino_t

  package func managementName(in entries: [InstanceEntry]) -> String {
    let label = "\(isolatedName) · \(identifier(in: entries))"
    guard let setAside else { return label }
    if !canRemove { return "\(isolatedName) · \(InstanceText.isolatedFileName(folder.lastPathComponent))" }
    let timestamp = setAside.replacingOccurrences(of: ".", with: ":")
    return "\(label) · Set aside \(timestamp)"
  }

  public var id: String { folder.path }
  public var name: String { InstanceText.shortName(record?.name ?? "Android") }
  package var isolatedName: String { InstanceText.isolatedName(record?.name ?? "Android") }
  package var editableName: String {
    String(InstanceText.cleanedName(record?.name ?? "Android").prefix(InstanceText.maximumNameLength))
  }

  /// Use the whole UUID if two folders have the same short ID.
  public func identifier(in entries: [InstanceEntry]) -> String {
    let id = originalID.uuidString
    let short = id.prefix(8)
    return entries.contains { $0.originalID != originalID && $0.originalID.uuidString.hasPrefix(short) }
      ? id : String(short)
  }

  /// The menu can stay open while someone restores or replaces a folder.
  func stillPresent() -> Bool {
    var info = stat()
    return lstat(folder.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
      && info.st_dev == device && info.st_ino == inode
  }
}

/// The folders that hold Android instances, in `Instances` in the app's support
/// folder. Each one has the engine's files and, beside them, the app's
/// `Instance.json`. The app never reads or changes the engine's files.
public struct InstanceStore: Sendable {
  static let setAsideMark = " set aside "

  let support: URL
  var root: URL { support.appending(path: "Instances", directoryHint: .isDirectory) }

  public init(support: URL = PlayerPaths.support) {
    self.support = support
  }

  var availableSpaceBytes: Int64? {
    // Setup can run before the first instance directory exists.
    var folder = root
    while !FileManager.default.fileExists(atPath: folder.path) {
      let parent = folder.deletingLastPathComponent()
      guard parent.path != folder.path else { return nil }
      folder = parent
    }
    guard let volume = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
      let bytes = volume.volumeAvailableCapacity, bytes >= 0
    else { return nil }
    return Int64(bytes)
  }

  public func directory(_ id: UUID) -> URL {
    root.appending(path: id.uuidString, directoryHint: .isDirectory)
  }

  /// Makes the folder and the record of a new instance. The engine makes its
  /// disks at the first start.
  func create(release: InstanceRecord.Release?, now: Date = .now) throws -> InstanceRecord {
    try createForSetup(release: release, now: now).record
  }

  /// Keep the folder we created open until the first start. Its UUID alone
  /// can't distinguish it from a restored copy.
  func createForSetup(
    release: InstanceRecord.Release?, now: Date = .now,
    write: (Data, URL) throws -> Void = InstanceRecord.writeData
  ) throws -> (record: InstanceRecord, folder: InstanceFolder) {
    try PlayerPaths.privateDirectory(support)
    try PlayerPaths.privateDirectory(root)
    let others = entries().filter { $0.instance != nil }.count
    let record = InstanceRecord(
      name: others == 0 ? "Android" : "Android \(others + 1)", created: now, release: release)
    let folder = directory(record.id)
    try PlayerPaths.privateDirectory(folder)
    let created = try InstanceFolder(folder)
    do {
      try record.write(in: folder, using: write)
    } catch {
      // Even an empty UUID folder appears in the picker. Never remove a
      // replacement or anything written before the failure.
      if (try? created.stillPresent()) == true { _ = rmdir(folder.path) }
      throw error
    }
    try created.check(folder)
    return (record, created)
  }

  /// Preparation failed before launch. Only discard the unchanged record and
  /// lock that we made. Never recursively remove an instance or its disks.
  func discardUnstarted(_ original: InstanceRecord, checking expected: InstanceFolder? = nil) {
    let folder = directory(original.id)
    guard let lock = try? InstanceLock(folder: folder, checking: expected) else { return }
    defer { withExtendedLifetime(lock) {} }
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
      Set(names) == [InstanceRecord.fileName, InstanceLock.fileName],
      original.discardIfUnchanged(in: folder)
    else { return }
    guard unlink(folder.appending(path: InstanceLock.fileName).path) == 0 else { return }
    _ = rmdir(folder.path)
  }

  fileprivate static func checkFolder(_ folder: URL) throws {
    var info = stat()
    let found = lstat(folder.path, &info) == 0
    if !found, errno == ENOENT {
      throw PlayerError(
        "The folder of this Android instance is gone. Restore it from a backup, or set up Android again.",
        damagedInstance: folder)
    }
    guard found, info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o700 == 0o700 else {
      throw PlayerError(
        "Emulatte can't open this Android instance's folder. Show it in the Finder and check its permissions.",
        damagedInstance: folder)
    }
    guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
      throw PlayerError(
        "The folder of this Android instance is not private to this Mac account, so Emulatte won't use it. Show it in the Finder and check who may open it.",
        damagedInstance: folder)
    }
  }

  /// The record of an instance that is there. A folder without one gets a new
  /// record, which the caller saves once it knows that the instance can be used.
  func record(of id: UUID) throws -> (record: InstanceRecord, saved: Bool) {
    let folder = directory(id)
    try Self.checkFolder(folder)
    do {
      if let record = try InstanceRecord.read(in: folder) { return (record, true) }
    } catch let error as PlayerError {
      throw PlayerError(error.message, damagedInstance: folder)
    }
    let made = Self.creationDate(of: folder)
    return (InstanceRecord(id: id, name: "Android", created: made ?? .now), false)
  }

  private static func creationDate(of folder: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.creationDate] as? Date
  }

  /// Every folder that is an instance or was set aside, the ones in use first.
  public func entries() -> [InstanceEntry] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    return names.sorted().compactMap { name -> InstanceEntry? in
      let folder = root.appending(path: name, directoryHint: .isDirectory)
      var info = stat()
      guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
      guard let parsed = InstanceFolderName(name) else { return nil }
      let state = InstanceRecord.FileState.inspect(folder)
      return InstanceEntry(
        folder: folder, originalID: parsed.id,
        contents: try? InstanceRecord.contents(
          in: folder, state: state, expectedID: parsed.setAside == nil ? nil : parsed.id),
        recordFile: state, folderCreated: Self.creationDate(of: folder),
        setAside: parsed.setAside, canRemove: parsed.canRemove, device: info.st_dev, inode: info.st_ino)
    }.sorted {
      ($0.instance == nil ? 1 : 0, $0.folder.path) < ($1.instance == nil ? 1 : 0, $1.folder.path)
    }
  }

  /// False only if the folder is certainly gone, such as after a removal or
  /// after setting the instance aside. Any other failure is no proof of that.
  ///
  /// A missing folder further up looks the same. This assumes that the support
  /// folder is on the disk that holds the home folder, where the app always puts
  /// it. If somebody moves it to another disk, an unmounted disk looks like
  /// instances that are gone.
  public func exists(_ id: UUID) -> Bool {
    var info = stat()
    return lstat(directory(id).path, &info) == 0 || errno != ENOENT
  }

  /// The name for app launchers and questions. Two instances can have the same
  /// name, and then the ID tells them apart as it does in the picker.
  public func shownName(of id: UUID) -> String {
    let entries = entries().filter { $0.instance != nil }
    guard let entry = entries.first(where: { $0.instance == id }) else {
      // The folder can disappear while a launcher waits for the switch.
      return LauncherApp.instanceName("Android", identifier: id.uuidString)
    }
    // Compare what people see. A long name can lose the part that differs.
    let shown = LauncherApp.instanceName(entry.name)
    let isShared = entries.contains { other in
      guard other.id != entry.id else { return false }
      if LauncherApp.instanceName(other.name) == shown { return true }
      // A pasted name can include another instance's short or full ID.
      let uuid = other.originalID.uuidString
      guard shown.hasSuffix(uuid.prefix(8)) || shown.hasSuffix(uuid) else { return false }
      return LauncherApp.instanceName(other.name, identifier: other.identifier(in: entries)) == shown
    }
    return LauncherApp.instanceName(
      entry.name, identifier: isShared ? entry.identifier(in: entries) : nil)
  }

  /// Whether another instance is here than the one named.
  func hasInstance(otherThan id: UUID?) -> Bool {
    entries().contains { $0.instance != nil && $0.instance != id }
  }

  private func isEntry(_ folder: URL) -> Bool {
    let name = folder.lastPathComponent
    let id = name.range(of: Self.setAsideMark).map { String(name[..<$0.lowerBound]) } ?? name
    return UUID(uuidString: id) != nil
      && folder.standardizedFileURL.path == root.appending(path: name).standardizedFileURL.path
  }

  @discardableResult
  private func check(_ entry: InstanceEntry) throws -> UUID {
    guard let id = entry.instance, directory(id).path == entry.id, entry.stillPresent() else {
      throw PlayerError("This Android instance changed. Choose it again from the updated list.")
    }
    return id
  }

  /// Only the display name changes. Reread the other settings under the record lock.
  public func rename(_ entry: InstanceEntry, to name: String) throws {
    try rename(entry, to: name, tools: nil)
  }

  package func rename(_ entry: InstanceEntry, to name: String, tools: InstanceTools?) throws {
    let trimmed = try InstanceText.proposedName(name)
    let previous = InstanceText.cleanedName(entry.record?.name ?? "Android")
    guard trimmed.filter({ !$0.isWhitespace }) != previous.filter({ !$0.isWhitespace }) else {
      throw PlayerError("Enter a different name. Changing only spaces keeps the same name.")
    }
    try check(entry)
    let manager = try SessionLock(support: support, shared: true)
    let lock = try InstanceLock(folder: entry.folder)
    defer { withExtendedLifetime((manager, lock)) {} }
    // Renaming still works offline. Always check vm.lock, even if the engine failed.
    if let tools, tools.features.contains(EngineWord.instanceHeld),
      let state = try? tools.engine.state(of: entry.folder), state.held == true
    {
      throw Self.engineBusy
    }
    try Self.requireIdleEngine(in: entry.folder)
    try check(entry)
    let updated = try InstanceRecord.update(in: entry.folder) { record in
      guard record.name == entry.record?.name else {
        throw PlayerError("This Android instance changed. Choose it again from the updated list.")
      }
      record.name = trimmed
    }
    guard updated != nil else {
      throw PlayerError("Emulatte couldn’t find this Android’s settings file, Instance.json. Check the instance folder and try again.")
    }
  }

  static let engineBusy = PlayerError(InstanceText.inUse)

  /// A previous manager may have quit while its engine is still shutting down.
  /// Under both app locks, ask about the engine's lock without creating it.
  private static func requireIdleEngine(in folder: URL, forRemoval: Bool = false) throws {
    let failed = PlayerError(forRemoval ? InstanceText.cannotCheckRemoval :
      "Emulatte couldn’t check whether Android is using this instance. Show its folder in the Finder and check the permissions on vm.lock.")
    let path = folder.appending(path: "vm.lock").path
    let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK
    #if canImport(Darwin)
      let fd = LockFile.open(path, flags)
    #else
      let fd = open(path, flags | O_CLOEXEC)
    #endif
    guard fd >= 0 else {
      if errno == ENOENT { return }
      throw failed
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == getuid(), info.st_nlink == 1
    else { throw failed }
    #if canImport(Darwin)
      guard let held = LockFile.exclusiveLockStatus(fd) else { throw failed }
      if held { throw engineBusy }
    #else
      // Linux tests only. F_GETLK there cannot see flock, so probe with a
      // nonblocking shared lock. Closing the descriptor releases it.
      if flock(fd, LOCK_SH | LOCK_NB) != 0 {
        throw errno == EWOULDBLOCK ? engineBusy : failed
      }
    #endif
  }

  /// Renames an instance's folder, which takes it out of use. Nothing is deleted.
  /// Returns its new place, or nil if the folder is already gone. Fails while
  /// Android runs from the instance.
  public func setAside(_ folder: URL, now: Date = .now) throws -> URL? {
    try setAside(folder, now: now) { true }
  }

  package func setAside(
    _ folder: URL, now: Date? = nil, checking expected: InstanceFolder? = nil,
    tools: InstanceTools? = nil, confirm: () throws -> Bool
  ) throws -> URL? {
    let name = folder.lastPathComponent
    guard UUID(uuidString: name) != nil, isEntry(folder) else {
      throw PlayerError("\(name) is not an Android instance.")
    }
    // Don't hold either lock while asking.
    let directory = try expected ?? InstanceFolder(folder, allowMissing: true)
    guard try confirm() else { throw CancellationError() }

    // Seconds keep the name unique.
    let date = InstanceFolderName.formatter()
    let target = root.appending(
      path: name + Self.setAsideMark + date.string(from: now ?? .now), directoryHint: .isDirectory)
    // InstanceLock can create a file. Check before touching the folder, then
    // check again under both locks immediately before the rename.
    guard try directory.stillPresent() else { return nil }
    let manager = try SessionLock(support: support, shared: true)
    let lock = try InstanceLock(folder: folder, checking: directory)
    defer { withExtendedLifetime((manager, lock)) {} }
    if let tools, tools.features.contains(EngineWord.instanceHeld),
      try tools.engine.state(of: folder).held == true
    {
      throw Self.engineBusy
    }
    try Self.requireIdleEngine(in: folder)
    guard try directory.stillPresent() else { return nil }
    #if canImport(Darwin)
      // RENAME_EXCL protects a folder that has the new name anyway.
      let renamed = renamex_np(folder.path, target.path, UInt32(RENAME_EXCL)) == 0
    #else
      let renamed = !FileManager.default.fileExists(atPath: target.path)
        && Glibc.rename(folder.path, target.path) == 0
    #endif
    guard renamed else {
      if errno == ENOENT { return nil }
      throw PlayerError(
        "Emulatte couldn't rename this instance's folder. \(String(cString: strerror(errno))). Nothing was changed.")
    }
    return target
  }

  private func checkRemovalTarget(_ entry: InstanceEntry) throws {
    if entry.instance != nil {
      try check(entry)
      return
    }
    let name = entry.folder.lastPathComponent
    guard entry.canRemove, root.appending(path: name).path == entry.id, entry.stillPresent()
    else { throw PlayerError(InstanceText.changedInstance) }
  }

  /// A live instance or a second copy can still use the same Mac preferences.
  /// Check again under Manager.lock, even if the list looked empty earlier.
  package func sharesPreferences(_ entry: InstanceEntry) throws -> Bool {
    let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
    for name in names where name != entry.folder.lastPathComponent {
      guard InstanceFolderName(name)?.id == entry.originalID else { continue }
      var info = stat()
      guard lstat(root.appending(path: name).path, &info) == 0 else {
        throw PlayerError(InstanceText.changedInstance)
      }
      if info.st_mode & S_IFMT == S_IFDIR { return true }
    }
    return false
  }

  /// Check twice, before asking and again under both locks after confirmation.
  func checkRemoval(_ entry: InstanceEntry, state: InstanceState) throws {
    try checkRemovalTarget(entry)
    try entry.checkRemovalRecord()
    guard state.held != true else { throw Self.engineBusy }
    if state.hasPendingUpdateForRemoval, entry.setAside == nil {
      throw PlayerError("An Android update is waiting. Start Android to finish the update or go back to the previous version before removing this instance.")
    }
    if case .other = state.kind, let reason = InstanceText.cannotStart(state.kind) {
      throw PlayerError(reason)
    }
  }

  func checkIdleForRemoval(_ entry: InstanceEntry, holding manager: SessionLock) throws {
    try manager.requireExclusive(in: support)
    try checkRemovalTarget(entry)
    let lock = try InstanceLock(folder: entry.folder)
    defer { withExtendedLifetime(lock) {} }
    try checkRemovalTarget(entry)
    try Self.requireIdleEngine(in: entry.folder, forRemoval: true)
  }

  @discardableResult
  func remove(
    _ entry: InstanceEntry, state: () throws -> InstanceState, confirmed: InstanceState? = nil,
    holding libraryLock: SessionLock? = nil, defaults: UserDefaults = .standard,
    move: (URL) throws -> URL? = Self.trash
  ) throws -> URL? {
    try checkRemovalTarget(entry)
    // Serialize removals of dated copies so the last one clears preferences.
    try libraryLock?.requireExclusive(in: support)
    let manager = try libraryLock ?? SessionLock(support: support, shared: entry.setAside == nil)
    let lock = try InstanceLock(folder: entry.folder)
    defer { withExtendedLifetime((manager, lock)) {} }
    let current = try state()
    try checkRemoval(entry, state: current)
    if entry.setAside != nil,
      current.hasPendingUpdateForRemoval || confirmed?.hasPendingUpdateForRemoval == true,
      confirmed != current
    {
      throw PlayerError(InstanceText.changedInstance)
    }
    try Self.requireIdleEngine(in: entry.folder, forRemoval: true)
    let shared = try sharesPreferences(entry)
    return try InstanceRecord.moveWithoutSettings(in: entry) { folder in
      let restoreAccessibility = shared ? nil : try InstancePreferences.forget(
        entry.originalID, defaults: defaults, support: support, stillPresent: entry.stillPresent)
      do {
        // Recheck after the preference write, immediately before the move.
        try checkRemovalTarget(entry)
        if entry.record == nil {
          let expected: InstanceRecord.FileState = entry.needsRecordSetAside ? .setAside : entry.recordFile
          guard InstanceRecord.FileState.inspect(folder) == expected else {
            throw PlayerError(InstanceText.changedInstance)
          }
        }
        try Self.requireIdleEngine(in: folder, forRemoval: true)
        return try move(folder)
      } catch {
        if shared { throw error }
        if entry.stillPresent() { restoreAccessibility?() }
        let following = HostStateStore(defaults: defaults, support: support)[entry.originalID]
        let match = following.off == Set(GuestHostState.Item.allCases)
          ? "Match this Mac is off." : "Match this Mac uses its defaults."
        throw PlayerError(
          "\(error.localizedDescription) Clipboard sharing, notifications and location sharing are off. \(match) Android sound is back at full volume and unmuted.")
      }
    }
  }

  private static func trash(_ folder: URL) throws -> URL? {
    #if canImport(Darwin)
      var place: NSURL?
      do {
        try FileManager.default.trashItem(at: folder, resultingItemURL: &place)
      } catch {
        throw PlayerError(
          "Emulatte couldn’t move this instance to the Trash. Show it in the Finder and check the folder’s permissions.")
      }
      return place as URL?
    #else
      throw PlayerError("This system has no Trash.")
    #endif
  }
}

extension InstanceStore {
  /// A setting of one instance, from its record. `fallback` if there is none.
  public func setting<Value: Codable>(_ key: String, of instance: UUID, fallback: Value) -> Value {
    let record = try? InstanceRecord.read(in: directory(instance))
    return record?.setting(key, as: Value.self) ?? fallback
  }

  /// Keeps a setting in the instance's record, so it moves and goes with the
  /// instance. An instance without a record has nowhere to keep one.
  public func save<Value: Codable>(_ value: Value, as key: String, of instance: UUID) throws {
    try Self.checkFolder(directory(instance))
    guard try InstanceRecord.update(in: directory(instance), recoveringIn: support, {
      try $0.set(value, for: key)
    }) != nil else {
      throw PlayerError("Emulatte couldn’t find this Android’s settings file, Instance.json. Check the instance folder and try again.")
    }
  }
}

extension InstanceSelection {
  /// Renames an instance's folder and returns its new place. Nothing is deleted.
  public static func setAside(_ folder: URL) throws -> URL? { try InstanceStore().setAside(folder) }
}

extension InstanceStore {
  /// Allocated bytes for an item on its own. Clones can share blocks, so use
  /// InstanceStorage for the instance total instead of adding these sizes.
  public static func allocatedBytes(_ url: URL) -> Int64 {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return 0 }
    var total = Int64(info.st_blocks) * 512
    guard info.st_mode & S_IFMT == S_IFDIR else { return total }
    for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
      total += allocatedBytes(url.appending(path: name))
    }
    return total
  }

  /// What a folder holds, the largest entries first. Shown before anything is removed.
  public static func contents(of folder: URL) -> [(name: String, bytes: Int64)] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return names.map { (name: $0, bytes: allocatedBytes(folder.appending(path: $0))) }
      .sorted { ($1.bytes, $0.name) < ($0.bytes, $1.name) }
  }

  /// One sentence about a folder's contents, for a question about removing it.
  public static func summary(of folder: URL, limit: Int = 4) -> String {
    let entries = contents(of: folder)
    guard !entries.isEmpty else { return "The folder is empty." }
    func size(_ bytes: Int64) -> String {
      ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    var parts = entries.prefix(limit).map { "\($0.name) (\(size($0.bytes)))" }
    if entries.count > limit { parts.append("\(entries.count - limit) more") }
    return "The folder holds \(parts.joined(separator: ", "))."
  }
}

extension InstanceRecord {
  /// For a folder that was set aside, whose name no longer is the instance's.
  static func decode(_ data: Data) -> InstanceRecord? {
    try? checkSize(data).decode(InstanceRecord.self, dates: .iso8601)
  }
}
