import AppLaunchers
import Foundation
import GameControls
import ImageStore
import RecordIO

extension PlayerData {
  package enum Group: String, CaseIterable, Sendable {
    case android = "Android instances"
    case images = "Downloaded Android images"
    case layouts = "Game control layouts and drafts"
    case launchers = "App launchers"
    case records = "Settings and records"
    case caches = "Caches and logs"
  }

  package struct Removal: Sendable {
    let paths: PlayerData
    var entries: [InstanceEntry] = []
    var items: [Item] = []
    var problems: [String] = []
    var emptyFolders: [URL] = []
    var imageFolders: [URL] = []
    var domains: Set<String> = [PlayerPaths.identifier]

    var savedMarks: Set<String> = []
    var retainedMarks: Set<String> = []

    package enum Review: Error {
      case changed(URL?)
      case keepInstances(String)
      case waitingUpdates([URL: InstanceState])
    }

    struct Item: Equatable, Sendable {
      let contents: [File]
      let url: URL
      let group: Group
      let device: dev_t
      let inode: ino_t
      let bytes: Int64
    }

    struct File: Equatable, Sendable {
      let url: URL
      let inode: ino_t
      let kind: mode_t
      let size: Int64
      let seconds: Int
      let nanoseconds: Int
    }

    /// AppKit and the preferences daemon can replace files while the sheet
    /// is open. Compare their names and kinds, then use the fresh identities.
    private func changedFile(_ old: Item, _ new: Item) -> URL? {
      if old == new { return nil }
      guard old.url.path == new.url.path, old.group == new.group, old.device == new.device,
        old.contents.count == new.contents.count else { return new.url }
      let parent = old.url.deletingLastPathComponent().path
      let systemFiles = Domain.allCases.contains { $0.folder(paths.library).path == parent }
      let placement = parent == paths.support.path && old.url.lastPathComponent.hasPrefix("Window-")
      let strict = [paths.gpu.path.lowercased(), paths.installers.path.lowercased()]
      for (a, b) in zip(old.contents.reversed(), new.contents.reversed()) where a != b {
        guard systemFiles || placement, a.url.path == b.url.path, a.kind == b.kind,
          a.kind == S_IFREG || a.kind == S_IFDIR else { return b.url }
        // Only the stopped engine and installer write these cache trees.
        let path = a.url.path.lowercased()
        if strict.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return b.url }
      }
      return systemFiles || placement ? nil : new.url
    }

    /// Name an added file before its parent, whose timestamp also changed.
    /// Keep paths on the confirmation sheet and out of logs.
    private func change(in current: Removal) -> URL? {
      let before = items.flatMap(\.contents)
      let after = current.items.flatMap(\.contents)
      let oldPaths = Set(before.map { $0.url.path })
      let newPaths = Set(after.map { $0.url.path })
      if let added = after.last(where: { !oldPaths.contains($0.url.path) }) { return added.url }
      if let missing = before.last(where: { !newPaths.contains($0.url.path) }) { return missing.url }
      for (old, new) in zip(items, current.items) {
        if let changed = changedFile(old, new) { return changed }
      }
      return nil
    }

    /// Take the lock before asking for a fresh inventory. Retain it through
    /// the report so another manager cannot start while the app is quitting.
    func confirm(_ refresh: () throws -> Removal) throws -> (Removal, SessionLock) {
      try paths.checkDirectories(paths.support)
      let manager = try SessionLock(support: paths.support)
      let current = try refresh()
      guard current.entries == entries, items.elementsEqual(current.items, by: { changedFile($0, $1) == nil }),
        current.domains == domains, current.savedMarks == savedMarks,
        current.problems == problems, current.emptyFolders == emptyFolders,
        current.imageFolders == imageFolders, current.retainedMarks == retainedMarks
      else { throw Review.changed(change(in: current)) }
      return (current, manager)
    }

    package var hasRemainingInstances: Bool { entries.contains { $0.stillPresent() } }

    /// Return true when the preferences file must remain. Check the actual
    /// folders after moving instances, while the library lock is still held.
    func clearPreferences(
      _ id: String, defaults: UserDefaults = .standard, main: String = PlayerPaths.identifier
    ) throws -> Bool {
      var kept: [String: Any] = [:]
      if id == main {
        let remaining = Set(entries.filter { $0.stillPresent() }.map(\.originalID))
        let keys = retainedMarks.union(AccessibilityConsent.retainedKeys(for: remaining, defaults: defaults))
        kept = (defaults.persistentDomain(forName: id) ?? [:]).filter { keys.contains($0.key) }
      }
      if kept.isEmpty {
        defaults.removePersistentDomain(forName: id)
      } else {
        defaults.setPersistentDomain(kept, forName: id)
      }
      guard defaults.synchronize() else {
        throw PlayerError("macOS couldn’t clear these preferences.")
      }
      return !kept.isEmpty
    }

    package func bytes(_ group: Group) -> Int64 {
      items.filter { $0.group == group }.reduce(0) { $0 + $1.bytes }
    }

    /// A preview grants no authority over a replacement file or a new instance.
    func remove(
      android: Bool, holding lock: SessionLock? = nil, confirmed: [URL: InstanceState] = [:],
      checkInstance: (InstanceEntry) throws -> InstanceState = { _ in InstanceState(kind: .none) },
      removeInstance: (InstanceEntry, InstanceState?, SessionLock) throws -> Void,
      trash: (URL) throws -> Void, clear: (String) throws -> Bool, finish: Bool = true
    ) throws -> [String] {
      RecoveredSettings.beginRemoval(in: paths.support)
      defer { RecoveredSettings.endRemoval(in: paths.support) }
      let store = InstanceStore(support: paths.support)
      try paths.checkDirectories(paths.support)
      let manager = try lock ?? SessionLock(support: paths.support)
      defer { withExtendedLifetime(manager) {} }
      try paths.checkDirectories(paths.instances)
      if try status(paths.instances) != nil {
        _ = try FileManager.default.contentsOfDirectory(atPath: paths.instances.path)
      }
      let current = store.entries()
      for entry in current where entry.canRemove { try store.checkIdleForRemoval(entry, holding: manager) }
      guard current == entries else {
        throw PlayerError("The list of Android instances changed. Try again.")
      }

      if android {
        var blocked: [String] = []
        var pending: [URL: InstanceState] = [:]
        for entry in entries where entry.canRemove {
          do {
            guard items.contains(where: { $0.url == entry.folder }) else {
              throw PlayerError("This folder contains protected files or could not be checked.")
            }
            let state = try checkInstance(entry)
            if entry.setAside != nil && state.kind == .pending { pending[entry.folder] = state }
          } catch {
            blocked.append(entry.folder.path + "\n" + error.localizedDescription)
          }
        }
        if !blocked.isEmpty { throw Review.keepInstances(blocked.joined(separator: "\n\n")) }
        if pending != confirmed {
          if pending.isEmpty { throw Review.changed(nil) }
          throw Review.waitingUpdates(pending)
        }
      }
      var left = problems
      func attempt(_ url: URL, _ work: () throws -> Void) {
        do { try work() } catch { left.append(url.path + "\n" + error.localizedDescription) }
      }
      if android {
        for entry in entries where items.contains(where: { $0.url == entry.folder }) {
          attempt(entry.folder) {
            try paths.checkDirectories(entry.folder)
            try removeInstance(entry, confirmed[entry.folder], manager)
          }
        }
      }

      let keepImages = !android || left.count > problems.count
        || entries.contains { entry in !items.contains { $0.url == entry.folder } }
      for item in items {
        let url = item.url
        if entries.contains(where: { $0.folder == url }) { continue }
        if item.group == .images && keepImages {
          if android { left.append(url.path + "\nKept for the remaining Android instances.") }
          continue
        }
        if url.deletingLastPathComponent().path == Domain.preferences.folder(paths.library).path {
          continue
        }
        attempt(url) {
          try paths.checkDirectories(url.deletingLastPathComponent())
          guard let info = try status(url) else { return }
          guard info.st_dev == item.device, info.st_ino == item.inode else {
            throw PlayerError("This item changed after Emulatte checked it.")
          }
          if item.group == .launchers || item.group == .layouts {
            if url.pathExtension == "app" {
              guard let id = PlayerData.launcherID(url.deletingLastPathComponent().lastPathComponent),
                try paths.ownsLauncher(url, id: id)
              else { throw PlayerError("This app changed after Emulatte checked it.") }
            }
            try trash(url)
          } else {
            try delete(item.contents, device: item.device)
          }
        }
      }
      for id in domains {
        let file = Domain.preferences.url(id, in: paths.library)
        attempt(file) {
          try paths.checkDirectories(file.deletingLastPathComponent())
          if let info = try status(file), info.st_mode & S_IFMT != S_IFREG {
            throw PlayerError("Check the preferences file.")
          }
          if try clear(id) { return }
          if unlink(file.path) != 0 && errno != ENOENT { throw fileError() }
        }
      }
      let folders = emptyFolders + (keepImages ? [] : imageFolders)
      for url in folders + [paths.launchers, paths.instances] {
        attempt(url) {
          try paths.checkDirectories(url.deletingLastPathComponent())
          if rmdir(url.path) != 0 && errno != ENOENT && errno != ENOTEMPTY { throw fileError() }
        }
      }
      left += finish ? finishRemoval(manager: manager) : remainingRecoveryFiles()
      return left
    }

    private func remainingRecoveryFiles() -> [String] {
      let folder = Support.recovered.inFolder(paths.support)
      do {
        try paths.checkDirectories(folder)
        guard try status(folder) != nil else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
          .filter(RecoveredSettings.owns).map { folder.appending(component: $0).path }
      } catch {
        return [folder.path + "\n" + error.localizedDescription]
      }
    }

    package func finishRemoval(manager: SessionLock) -> [String] {
      var left = remainingRecoveryFiles()
      do {
        try paths.checkDirectories(paths.support)
        try manager.removeFile(in: paths.support)
      } catch { left.append(error.localizedDescription) }
      if left.isEmpty, rmdir(paths.support.path) != 0, errno != ENOTEMPTY && errno != ENOENT {
        left.append(paths.support.path + "\n" + fileError().localizedDescription)
      }
      return left
    }

    /// Refuse a mounted volume before listing its children. Check again when
    /// deleting, including for mounts made after the confirmation.
    private static func inspect(
      _ url: URL, device: dev_t, files: inout [File], bytes: inout Int64
    ) throws {
      guard let info = try status(url), info.st_dev == device else {
        throw PlayerError("Check this folder for a mounted volume. Eject it and try again.")
      }
      #if canImport(Darwin)
        let changed = info.st_ctimespec
      #else
        let changed = info.st_ctim
      #endif
      files.append(File(url: url, inode: info.st_ino, kind: info.st_mode & S_IFMT, size: Int64(info.st_size),
        seconds: changed.tv_sec, nanoseconds: changed.tv_nsec))
      bytes += Int64(info.st_blocks) * 512
      if info.st_mode & S_IFMT == S_IFDIR {
        for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
          try inspect(url.appending(component: name), device: device, files: &files, bytes: &bytes)
        }
      }
    }

    /// Children precede their folders. Never walk into a newly added folder
    /// or remove a file that did not appear in the confirmed inventory.
    func delete(_ contents: [File], device: dev_t) throws {
      for file in contents.reversed() {
        let url = file.url
        try paths.checkDirectories(url.deletingLastPathComponent())
        guard let info = try status(url) else { continue }
        guard info.st_dev == device else {
          throw PlayerError("Eject the volume mounted at \(url.path) and try again.")
        }
        guard info.st_ino == file.inode else {
          throw PlayerError("This item changed after Emulatte checked it.")
        }
        if url.deletingLastPathComponent().path == Support.recovered.inFolder(paths.support).path,
          RecoveredSettings.managed(url) == nil {
          // The final scan lists protected copies that remain.
          continue
        }
        if info.st_mode & S_IFMT == S_IFDIR {
          if rmdir(url.path) != 0 { throw fileError() }
        } else if unlink(url.path) != 0 { throw fileError() }
      }
    }

    mutating func add(_ url: URL, _ group: Group, instance: InstanceEntry? = nil) {
      do {
        guard let info = try status(url) else { return }
        if group == .records || group == .layouts || group == .images, info.st_mode & S_IFMT == S_IFDIR,
          url.deletingLastPathComponent().path != Domain.state.folder(paths.library).path
        {
          throw PlayerError("A folder is in place of a file. Check its contents.")
        }
        guard let parent = try status(url.deletingLastPathComponent()) else { throw Review.changed(nil) }
        var contents: [File] = []
        var bytes: Int64 = 0
        try Self.inspect(url, device: parent.st_dev, files: &contents, bytes: &bytes)
        if let instance, let usage = InstanceStorage.measure(instance, state: nil) {
          bytes = usage.total.allocated
        }
        items.append(Item(contents: contents, url: url, group: group, device: info.st_dev,
          inode: info.st_ino, bytes: bytes))
      } catch { problems.append(url.path + "\n" + error.localizedDescription) }
    }

    mutating func names(_ url: URL) -> [String] {
      do {
        try paths.checkDirectories(url)
        guard try status(url) != nil else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
      } catch {
        problems.append(url.path + "\n" + error.localizedDescription)
        return []
      }
    }
  }

  /// Check every component below the account home or the system temporary root.
  /// In particular, lstat on the last component alone would follow a linked parent.
  private func checkDirectories(_ url: URL) throws {
    let home = library.deletingLastPathComponent()
    if url.path != temporary.path && url.path != home.path {
      let parent = url.deletingLastPathComponent()
      guard parent.path != url.path else { throw PlayerError("Unexpected folder.") }
      try checkDirectories(parent)
    }
    if let info = try status(url), info.st_mode & S_IFMT != S_IFDIR {
      throw PlayerError("Check this folder. Emulatte skips symbolic links.\n\n\(url.path)")
    }
  }

  private func ownsLauncher(_ item: URL, id: String) throws -> Bool {
    try checkDirectories(item.appending(component: "Contents"))
    let file = item.appending(path: "Contents/Info.plist")
    guard let info = try status(file), info.st_mode & S_IFMT == S_IFREG else {
      throw PlayerError("Could not check this app’s identity.")
    }
    let plist = try PropertyListSerialization.propertyList(
      from: RecordFile.read(file, limit: 1 << 20), format: nil) as? [String: Any]
    return plist?["CFBundleIdentifier"] as? String == id
  }

  func preview(
    saved: Set<String> = [], fingerprint: (URL) -> String = { $0.path }
  ) throws -> Removal {
    var plan = Removal(paths: self)
    try checkDirectories(support)
    try checkDirectories(instances)
    if try status(instances) != nil {
      let names = try FileManager.default.contentsOfDirectory(atPath: instances.path)
      plan.entries = InstanceStore(support: support).entries()
      // Also report older or localised names that the instance list may
      // not recognise yet. They never become removal candidates.
      let listed = Set(plan.entries.map { $0.folder.lastPathComponent })
      for name in names.sorted() where !listed.contains(name) {
        guard let mark = name.range(of: InstanceStore.setAsideMark),
          UUID(uuidString: String(name[..<mark.lowerBound])) != nil else { continue }
        let folder = instances.appending(component: name)
        plan.problems.append(folder.path + "\nThe folder name changed. Check it in the Finder. Remove individual instances in Android Runtime.")
      }
      for entry in plan.entries {
        if entry.canRemove {
          plan.add(entry.folder, .android, instance: entry)
        } else {
          plan.problems.append(entry.folder.path + "\nThe folder name changed. Check it in the Finder. Remove individual instances in Android Runtime.")
        }
      }
    }
    for kind in Support.allCases {
      switch kind {
      case .manager, .launchers: continue
      case .images, .testImages:
        let root = kind.inFolder(support)
        for part in ImageFiles.Folder.allCases {
          let folder = part.url(in: root)
          for name in plan.names(folder) where part.owns(name) {
            plan.add(folder.appending(component: name), .images)
          }
          plan.imageFolders.append(folder)
        }
        plan.imageFolders.append(root)
      case .recovered:
        let folder = kind.inFolder(support)
        for name in plan.names(folder) {
          let file = folder.appending(component: name)
          if RecoveredSettings.managed(file) != nil { plan.add(file, .records) }
        }
        plan.emptyFolders.append(folder)
      case .displays:
        let folder = kind.inFolder(support)
        for name in plan.names(folder) where name.hasSuffix(".lock") {
          if let port = Int(name.dropLast(5)), port >= 0 {
            plan.add(Self.displayLock(port, in: support), .records)
          }
          let changes = Self.displayChanges(in: support)
          if name == changes.lastPathComponent { plan.add(changes, .records) }
        }
        plan.emptyFolders.append(folder)
      case .session: plan.add(kind.inFolder(support), .records)
      }
    }
    let partial = "." + Support.session.rawValue + "."
    for name in plan.names(support) {
      if name.hasPrefix(partial), let id = UUID(uuidString: String(name.dropFirst(partial.count))) {
        plan.add(Self.sessionPartial(Support.session.inFolder(support), id: id), .records)
      }
      let id = String(name.dropFirst("Window-".count).dropLast(".json".count))
      if (Self.isLauncherID(id) || id == PlayerPaths.identifier), placement(id).lastPathComponent == name {
        plan.domains.insert(id)
        plan.add(placement(id), .records)
      }
    }
    for folder in [drafts, controls] {
      for name in plan.names(folder) where name.hasSuffix(".json") {
        let stem = name.dropLast(5)
        let package = String(stem.first == "~" ? stem.dropFirst() : stem)
        if package.contains("."), !package.hasSuffix("."), ProfileStore.isPackageName(package) {
          plan.add(folder.appending(component: name), .layouts)
        }
      }
      plan.emptyFolders.append(folder)
    }
    for key in plan.names(launchers) {
      guard let id = Self.launcherID(key) else { continue }
      plan.domains.insert(id)
      let folder = launchers.appending(component: key)
      for name in plan.names(folder) {
        let item = folder.appending(component: name)
        if LauncherApp.isStaging(name) {
          plan.add(item, .launchers)
        } else if name.hasSuffix(".app") {
          do {
            if try ownsLauncher(item, id: id) { plan.add(item, .launchers) }
          } catch { plan.problems.append(item.path + "\n" + error.localizedDescription) }
        }
      }
      plan.emptyFolders.append(folder)
    }
    for kind in Domain.allCases {
      for name in plan.names(kind.folder(library)) where kind.suffix.isEmpty || name.hasSuffix(kind.suffix) {
        let id = String(name.dropLast(kind.suffix.count))
        guard id == PlayerPaths.identifier || Self.isLauncherID(id) else { continue }
        plan.domains.insert(id)
        plan.add(kind.url(id, in: library), kind == .cache ? .caches : .records)
      }
    }
    for name in plan.names(temporary) {
      let url = temporary.appending(component: name)
      if Scratch.allCases.contains(where: { $0.owns(name) }) {
        plan.add(url, .caches)
      } else if name.hasPrefix(Self.runtimePrefix), name.utf8.count == Self.runtimePrefix.utf8.count + 6,
        let folder = try? status(url), folder.st_mode & S_IFMT == S_IFDIR,
        let marker = try? status(Self.runtimeMarker(url)), marker.st_mode & S_IFMT == S_IFREG
      {
        plan.add(url, .caches)
      }
    }
    guard !saved.isEmpty else { return plan }
    plan.savedMarks = saved
    // An ancestor mark alone cannot tell us if a saved file still exists.
    // Match the exact saved paths in this scan, then rebuild their ancestors.
    var protected = Set<String>()
    var retained = Set<String>()
    func ancestors(_ url: URL, visit: (URL) -> Void) {
      var current = url
      while current.path != "/" {
        visit(current)
        current.deleteLastPathComponent()
      }
    }
    func match(_ url: URL) {
      let key = "saved." + fingerprint(url)
      guard saved.contains(key), retained.insert(key).inserted else { return }
      ancestors(url) { ancestor in
        protected.insert(ancestor.path)
        let parent = "containsSaved." + fingerprint(ancestor)
        if saved.contains(parent) { retained.insert(parent) }
      }
    }
    for item in plan.items {
      ancestors(item.url, visit: match)
      for file in item.contents.dropFirst() { match(file.url) }
    }
    for folder in plan.emptyFolders + plan.imageFolders where (try? status(folder)) != nil {
      ancestors(folder, visit: match)
    }
    // When a scan is incomplete, keep the hashes for the next attempt.
    plan.retainedMarks = plan.problems.isEmpty ? retained : saved
    func protects(_ url: URL) -> Bool {
      if protected.contains(url.path) { return true }
      var shared = false
      ancestors(url) { if retained.contains("saved." + fingerprint($0)) { shared = true } }
      return shared
    }
    var excluded: [String] = []
    plan.items.removeAll { item in
      guard protects(item.url) else { return false }
      excluded.append(item.url.path + "\nThis location was chosen for sharing or saving files.")
      return true
    }
    plan.problems += excluded
    plan.emptyFolders.removeAll(where: protects)
    plan.imageFolders.removeAll(where: protects)
    plan.domains = plan.domains.filter { !protects(Domain.preferences.url($0, in: library)) }
    return plan
  }
}

private func status(_ url: URL) throws -> stat? {
  var info = stat()
  if lstat(url.path, &info) == 0 { return info }
  if errno == ENOENT { return nil }
  throw fileError()
}

private func fileError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
