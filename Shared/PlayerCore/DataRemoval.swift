import AppLaunchers
import Foundation
import GameControls
import ImageStore

extension PlayerData {
  package enum Group: String, CaseIterable, Sendable {
    case android = "Android instances"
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

    struct Item: Sendable {
      let url: URL
      let group: Group
      let device: dev_t
      let inode: ino_t
      let bytes: Int64
    }

    package func bytes(_ group: Group) -> Int64 {
      items.filter { $0.group == group }.reduce(0) { $0 + $1.bytes }
    }

    /// A preview grants no authority over a replacement file or a new instance.
    func remove(
      android: Bool, removeInstance: (InstanceEntry) throws -> Void,
      trash: (URL) throws -> Void, clear: (String) throws -> Void, finish: Bool = true
    ) throws -> [String] {
      let store = InstanceStore(support: paths.support)
      try paths.checkDirectories(paths.support)
      let manager = try SessionLock(support: paths.support, shared: true)
      defer { withExtendedLifetime(manager) {} }
      try paths.checkDirectories(paths.instances)
      if try status(paths.instances) != nil {
        _ = try FileManager.default.contentsOfDirectory(atPath: paths.instances.path)
      }
      let current = store.entries()
      for entry in current { try store.withRemovalLocks(entry) {} }
      guard current == entries else {
        throw PlayerError("The list of Android instances changed. Try again.")
      }

      var left = problems
      func attempt(_ url: URL, _ work: () throws -> Void) {
        do { try work() } catch { left.append(url.path + "\n" + error.localizedDescription) }
      }
      if android {
        for entry in entries where items.contains(where: { $0.url == entry.folder }) {
          attempt(entry.folder) {
            try paths.checkDirectories(entry.folder)
            if entry.instance != nil {
              try removeInstance(entry)
            } else {
              try store.withRemovalLocks(entry) { try trash(entry.folder) }
            }
          }
        }
      }

      let keepImages = !android || left.count > problems.count
        || entries.contains { entry in !items.contains { $0.url == entry.folder } }
      for item in items {
        let url = item.url
        if entries.contains(where: { $0.folder == url }) { continue }
        if item.group == .android && keepImages {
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
          if item.group == .launchers {
            if url.pathExtension == "app" {
              guard let id = PlayerData.launcherID(url.deletingLastPathComponent().lastPathComponent),
                try paths.ownsLauncher(url, id: id)
              else { throw PlayerError("This app changed after Emulatte checked it.") }
            }
            try trash(url)
          } else {
            try FileManager.default.removeItem(at: url)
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
          try clear(id)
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
      if finish { left += finishRemoval() }
      return left
    }

    /// The library holds Launchers.lock until the person closes the report.
    package func finishRemoval() -> [String] {
      var left: [String] = []
      // The manager lock may have been created after the preview.
      for name in [Support.manager, .launchers] {
        let url = name.inFolder(paths.support)
        do {
          try paths.checkDirectories(paths.support)
          if unlink(url.path) != 0 && errno != ENOENT { throw fileError() }
        } catch { left.append(url.path + "\n" + error.localizedDescription) }
      }
      if left.isEmpty, rmdir(paths.support.path) != 0, errno != ENOTEMPTY && errno != ENOENT {
        left.append(paths.support.path + "\n" + fileError().localizedDescription)
      }
      return left
    }

    mutating func add(_ url: URL, _ group: Group) {
      do {
        guard let info = try status(url) else { return }
        if group == .records || group == .android, info.st_mode & S_IFMT == S_IFDIR,
          url.deletingLastPathComponent().path != paths.instances.path,
          url.deletingLastPathComponent().path != Domain.state.folder(paths.library).path
        {
          throw PlayerError("A folder is in place of a file. Check its contents.")
        }
        items.append(Item(url: url, group: group, device: info.st_dev, inode: info.st_ino,
          bytes: InstanceStore.allocatedBytes(url)))
      } catch { problems.append(url.path + "\n" + error.localizedDescription) }
    }

    mutating func names(_ url: URL) -> [String] {
      do {
        try paths.checkDirectories(url)
        guard try status(url) != nil else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: url.path)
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
      throw PlayerError("Check the folder at \(url.path). Emulatte skips symbolic links.")
    }
  }

  private func ownsLauncher(_ item: URL, id: String) throws -> Bool {
    try checkDirectories(item.appending(component: "Contents"))
    let file = item.appending(path: "Contents/Info.plist")
    guard let info = try status(file), info.st_mode & S_IFMT == S_IFREG else {
      throw PlayerError("Could not check this app’s identity.")
    }
    let plist = try PropertyListSerialization.propertyList(
      from: Data(contentsOf: file), format: nil) as? [String: Any]
    return plist?["CFBundleIdentifier"] as? String == id
  }

  func preview(protected: (URL) -> Bool = { _ in false }) throws -> Removal {
    var plan = Removal(paths: self)
    try checkDirectories(support)
    try checkDirectories(instances)
    if try status(instances) != nil {
      _ = try FileManager.default.contentsOfDirectory(atPath: instances.path)
      plan.entries = InstanceStore(support: support).entries()
      for entry in plan.entries { plan.add(entry.folder, .android) }
    }
    for kind in Support.allCases {
      switch kind {
      case .manager, .launchers: continue
      case .images, .testImages:
        let root = kind.inFolder(support)
        for part in ImageFiles.Folder.allCases {
          let folder = part.url(in: root)
          for name in plan.names(folder) where part.owns(name) {
            plan.add(folder.appending(component: name), .android)
          }
          plan.imageFolders.append(folder)
        }
        plan.imageFolders.append(root)
      case .displays:
        let folder = kind.inFolder(support)
        for name in plan.names(folder) where name.hasSuffix(".lock") {
          if let port = Int(name.dropLast(5)), port >= 0 {
            plan.add(Self.displayLock(port, in: support), .records)
          }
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
        let package = String(name.dropLast(5).drop(while: { $0 == "~" }))
        if ProfileStore.isPackageName(package) { plan.add(folder.appending(component: name), .records) }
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
    var excluded: [String] = []
    plan.items.removeAll { item in
      guard protected(item.url) else { return false }
      excluded.append(item.url.path + "\nThis location was chosen for sharing or saving files.")
      return true
    }
    plan.problems += excluded
    plan.emptyFolders.removeAll(where: protected)
    plan.imageFolders.removeAll(where: protected)
    plan.domains = plan.domains.filter { !protected(Domain.preferences.url($0, in: library)) }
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
