import Foundation
import Testing
import TestSupport

@testable import PlayerCore

struct DataRemovalTests {
  private let files = FileManager.default

  private func home(_ run: (PlayerData, InstanceStore, URL) throws -> Void) throws {
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(component: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let data = PlayerData(home: root, temporary: root.appending(component: "tmp"))
    try PlayerPaths.privateDirectory(data.support)
    try PlayerPaths.privateDirectory(data.temporary)
    try run(data, InstanceStore(support: data.support), root.appending(component: "Trash"))
  }

  private func write(_ file: URL, data: Data = Data("keep".utf8)) throws {
    try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: file)
  }

  @Test func onlyListedDataGoes() throws {
    try home { paths, store, trash in
      let first = try store.create(release: nil)
      let second = try store.create(release: nil)
      let aside = try #require(try store.setAside(store.directory(second.id)))
      let key = String(repeating: "b", count: 32)
      let id = try #require(PlayerData.launcherID(key))
      let folder = paths.launchers.appending(component: key)
      let app = folder.appending(component: "Notes.app")
      try write(app.appending(path: "Contents/Info.plist"), data: PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": id], format: .binary, options: 0))
      let shared = paths.support.appending(path: "My files/photo.png")
      let untouched = [shared, folder.appending(component: "mine.txt"),
        paths.temporary.appending(path: "ap.123456/my.socket"),
        paths.controls.appending(component: "my movie.mov"),
        paths.controls.appending(component: "notes.json"),
        paths.controls.appending(component: "~~todo.json"),
        paths.controls.appending(component: "~~com.app.json"),
        paths.library.appending(path: "Preferences/org.local.emulatte.other.plist")]
      for file in untouched { try write(file) }
      let runtime = paths.temporary.appending(component: "ap.Abc123")
      let removed = [paths.placement(id), paths.controls.appending(component: "com.app.json"),
        paths.drafts.appending(component: "com.app.json"), paths.controls.appending(component: "~com.App.json"),
        PlayerData.runtimeMarker(runtime),
        paths.gpu.appending(component: "cache"), paths.installers.appending(component: "app.apk")]
        + PlayerData.Domain.allCases.map { $0.url(id, in: paths.library) }
        + PlayerData.Scratch.allCases.map { $0.makeURL(in: paths.temporary).appending(component: "test") }
      for file in removed { try write(file) }
      for kind in PlayerData.Support.allCases where kind != .manager && kind != .launchers {
        let url = kind.inFolder(paths.support)
        switch kind {
        case .recovered:
          let copy = try #require(RecoveredSettings.preserve(
            Data([1]), record: "runtimeConfiguration", message: "", support: paths.support))
          #expect(copy.deletingLastPathComponent().path == url.path)
          let temporary = url.appending(component: "." + UUID().uuidString)
          try write(temporary)
          try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        case .session: try write(url)
        case .displays:
          try write(PlayerData.displayLock(2, in: paths.support))
          try write(PlayerData.displayChanges(in: paths.support))
        default: try write(url.appending(path: "Images/installed.json"))
        }
      }
      try files.createSymbolicLink(at: paths.cache.appending(component: "link"),
        withDestinationURL: shared.deletingLastPathComponent())
      let plan = try paths.preview()
      try files.createDirectory(at: trash, withIntermediateDirectories: true)
      func move(_ url: URL) throws {
        let destination = trash.appending(component: url.deletingLastPathComponent().lastPathComponent)
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        try files.moveItem(at: url, to: destination.appending(component: url.lastPathComponent))
      }
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      var cleared = Set<String>()
      let left = try plan.remove(android: true) { entry, confirmed, manager in
        try store.remove(entry, state: { InstanceState(kind: .none) }, confirmed: confirmed,
          holding: manager, defaults: defaults) {
          try move($0)
          return nil
        }
      } trash: { try move($0) } clear: { cleared.insert($0); return false }
      #expect(left.isEmpty)
      #expect(cleared == [PlayerPaths.identifier, id])
      for url in [app, store.directory(first.id), aside, removed[1], removed[2], removed[3]] {
        #expect(files.fileExists(atPath: trash.appending(component: url.deletingLastPathComponent().lastPathComponent)
          .appending(component: url.lastPathComponent).path))
      }
      for file in untouched { #expect(try Data(contentsOf: file) == Data("keep".utf8)) }
      for file in removed { #expect(!files.fileExists(atPath: file.path)) }
      for kind in PlayerData.Support.allCases { #expect(!files.fileExists(atPath: kind.inFolder(paths.support).path)) }
    }
  }

  @Test func removalBlocksConcurrentRecoveryAndReportsLateFiles() throws {
    try home { paths, _, _ in
      let plan = try paths.preview()
      let folder = PlayerData.Support.recovered.inFolder(paths.support)
      let late = folder.appending(component: "launcherApps-" + String(repeating: "a", count: 64) + ".json")
      let left = try plan.remove(android: false) { _, _, _ in Issue.record("Removed an instance") }
        trash: { _ in } clear: { _ in
          let done = DispatchSemaphore(value: 0)
          Thread.detachNewThread {
            let saved = RecoveredSettings.preserve(
              Data([1]), record: "runtimeConfiguration", message: "", support: paths.support)
            #expect(saved == nil)
            done.signal()
          }
          done.wait()
          try write(late)
          return false
        }
      #expect(left.contains(late.path))
      #expect(RecoveredSettings.preserve(
        Data([1]), record: "runtimeConfiguration", message: "", support: paths.support) != nil)
    }
  }

  @Test(arguments: [true, false])
  func changedRecoveryPermissionsKeepTheFileAndReportIt(beforePreview: Bool) throws {
    try home { paths, _, _ in
      let copy = try #require(RecoveredSettings.preserve(
        Data([7]), record: "launcherApps", message: "", support: paths.support))
      func change() throws {
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path)
      }
      if beforePreview { try change() }
      let plan = try paths.preview()
      #expect(plan.items.contains { $0.url.path == copy.path } == !beforePreview)
      if !beforePreview { try change() }
      let left = try plan.remove(android: false) { _, _, _ in Issue.record("Removed an instance") }
        trash: { _ in } clear: { _ in false }
      #expect(left.contains(copy.path))
      #expect(try Data(contentsOf: copy) == Data([7]))
    }
  }

  @Test func onlyRecoveryCopiesEnterTheInventory() throws {
    try home { paths, _, _ in
      let record = "accessibilitySharing.attached." + UUID().uuidString
      let copy = try #require(RecoveredSettings.preserve(
        "damaged", record: record, message: "", support: paths.support))
      let personal = copy.deletingLastPathComponent().appending(component: "my notes.json")
      try write(personal)
      let plan = try paths.preview()
      #expect(plan.items.contains { $0.url.path == copy.path && $0.group == .records })
      #expect(!plan.items.contains { $0.url.path == personal.path })
      let left = try plan.remove(android: false) { _, _, _ in Issue.record("Removed an instance") }
        trash: { _ in } clear: { _ in false }
      #expect(left.isEmpty)
      #expect(!files.fileExists(atPath: copy.path))
      #expect(files.fileExists(atPath: personal.path))
    }
  }

  @Test func mixedFoldersAndReplacedLaunchersKeepPersonalFiles() throws {
    try home { paths, _, _ in
      let images = PlayerData.Support.images.inFolder(paths.support)
      let personal = [images.appending(path: "Images/screenshot.png"),
        images.appending(path: "Chunks/notes.xz"),
        PlayerData.Support.displays.inFolder(paths.support).appending(component: "my.lock")]
      let removed = [images.appending(path: "Staging/boot.img"),
        images.appending(path: "Chunks/" + String(repeating: "b", count: 64) + ".xz.part"),
        PlayerData.displayLock(1, in: paths.support)]
      for url in personal + removed { try write(url) }
      let key = String(repeating: "a", count: 32)
      let app = paths.launchers.appending(path: key + "/Plum.app")
      let file = app.appending(path: "Contents/Info.plist")
      func identify(_ id: String) throws {
        try write(file, data: PropertyListSerialization.data(
          fromPropertyList: ["CFBundleIdentifier": id], format: .binary, options: 0))
      }
      try identify(#require(PlayerData.launcherID(key)))
      let plan = try paths.preview()
      try identify("org.example.other")
      let left = try plan.remove(android: true, removeInstance: { _, _, _ in },
        trash: { _ in Issue.record("Moved a different app") }, clear: { _ in false })
      #expect(left.contains { $0.contains(app.path) })
      for url in personal { #expect(files.fileExists(atPath: url.path)) }
      for url in removed { #expect(!files.fileExists(atPath: url.path)) }
    }
  }

  @Test func exportsInsideAppStorageAreExcluded() throws {
    try home { paths, _, _ in
      let export = paths.controls.appending(component: "com.example.json")
      let working = paths.controls.appending(component: "com.other.json")
      let photo = paths.cache.appending(path: "Saved/screenshot.png")
      for url in [export, working, photo] { try write(url) }
      let plan = try paths.preview(saved: ["saved." + export.path, "saved." + photo.path])
      let left = try plan.remove(android: true, removeInstance: { _, _, _ in }, trash: {
        try files.moveItem(at: $0, to: paths.library.appending(component: "Trash"))
      }, clear: { _ in false })
      #expect(left.count == 2)
      #expect(try Data(contentsOf: export) == Data("keep".utf8))
      #expect(try Data(contentsOf: photo) == Data("keep".utf8))
      #expect(!files.fileExists(atPath: working.path))
    }
  }

  @Test func keepInstancesAndTheDownloadedRelease() throws {
    try home { paths, store, _ in
      let record = try store.create(release: TestRelease.make(1))
      let image = PlayerData.Support.images.inFolder(paths.support).appending(path: "Images/installed.json")
      try write(image)
      try write(paths.placement(PlayerPaths.identifier))
      let left = try paths.preview().remove(android: false, removeInstance: { _, _, _ in Issue.record("removed") },
        trash: { _ in Issue.record("trashed") }, clear: { _ in false })
      #expect(left.isEmpty)
      #expect(store.entries().first?.record == record)
      #expect(files.fileExists(atPath: image.path))
      #expect(!files.fileExists(atPath: paths.placement(PlayerPaths.identifier).path))
    }
  }

  @Test(arguments: [true, false])
  func remainingInstancesKeepTheirSharingChoices(remove: Bool) throws {
    try home { paths, store, trash in
      let first = try store.create(release: nil)
      let second = try store.create(release: nil)
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let guest = UUID()
      let allowed = "accessibilitySharing.\(first.id).\(UUID())"
      let denied = "accessibilitySharing.\(second.id).\(guest)"
      let linked = "accessibilitySharing.attached.\(guest)"
      let revision = UUID().uuidString
      defaults.setPersistentDomain([
        allowed: revision, denied: "denied", linked: "revoked", "unrelated": true,
        "accessibilitySharing.\(UUID()).\(UUID())": "denied",
        "accessibilitySharing.attached.\(UUID())": "denied",
      ], forName: suite)
      let file = PlayerData.Domain.preferences.url(PlayerPaths.identifier, in: paths.library)
      try write(file)
      let plan = try paths.preview()
      let left = try plan.remove(android: remove) { entry, confirmed, manager in
        try store.remove(entry, state: { InstanceState(kind: .none) }, confirmed: confirmed,
          holding: manager, defaults: defaults) { url in
          if entry.originalID == second.id { throw PlayerError("Trash unavailable") }
          try files.moveItem(at: url, to: trash)
          return trash
        }
      } trash: { _ in Issue.record("Unexpected move") } clear: { _ in
        try plan.clearPreferences(suite, defaults: defaults, main: suite)
      }
      #expect(left.count == (remove ? 1 : 0))
      #expect(files.fileExists(atPath: file.path))
      var expected = [denied: "denied", linked: "revoked"]
      if !remove { expected[allowed] = revision }
      #expect(defaults.persistentDomain(forName: suite) as? [String: String] == expected)
    }
  }

  @Test func aRunningEngineBlocksEverythingEvenWhenKeepingInstances() throws {
    try home { paths, store, _ in
      _ = try store.create(release: nil)
      _ = try store.create(release: nil)
      let plan = try paths.preview()
      let folder = try #require(plan.entries.last?.folder)
      let file = folder.appending(component: "vm.lock")
      let engine = Process()
      let ready = Pipe(), stop = Pipe()
      engine.executableURL = URL(filePath: "/usr/bin/env")
      engine.arguments = ["python3", "-B", "-c", """
        import fcntl, sys
        with open(sys.argv[1], "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            print("1", flush=True)
            sys.stdin.read()
        """, file.path]
      engine.standardOutput = ready
      engine.standardInput = stop
      try launchProcess(engine)
      defer {
        stop.fileHandleForWriting.closeFile()
        engine.waitUntilExit()
      }
      try #require(ready.fileHandleForReading.readData(ofLength: 1) == Data("1".utf8))
      for android in [true, false] {
        #expect(throws: PlayerError.self) {
          try plan.remove(android: android, removeInstance: { _, _, _ in Issue.record("removed") },
            trash: { _ in Issue.record("trashed") }, clear: { _ in Issue.record("cleared"); return false })
        }
      }
      #expect(store.entries().count == 2)
    }
  }

  @Test func aFailedMoveAndLinkedParentLeaveOtherWorkIntact() throws {
    try home { paths, store, _ in
      let record = try store.create(release: nil)
      let file = paths.controls.appending(component: "com.test.json")
      try write(file)
      try write(paths.placement(PlayerPaths.identifier))
      let plan = try paths.preview()
      let outside = paths.library.appending(component: "Shared")
      try files.moveItem(at: paths.controls, to: outside)
      try files.createSymbolicLink(at: paths.controls, withDestinationURL: outside)
      let left = try plan.remove(android: true, removeInstance: { _, _, _ in throw PlayerError("busy") },
        trash: { _ in }, clear: { _ in false })
      #expect(left.contains { $0.contains(store.directory(record.id).path) })
      #expect(left.contains { $0.contains(file.path) })
      #expect(files.fileExists(atPath: outside.appending(component: "com.test.json").path))
      #expect(!files.fileExists(atPath: paths.placement(PlayerPaths.identifier).path))
    }
  }

  @Test func systemRewritesUseFreshIdentitiesWithoutAnotherQuestion() throws {
    try home { paths, _, _ in
      let id = PlayerPaths.identifier
      let rewrites = [
        PlayerData.Domain.preferences.url(id, in: paths.library),
        PlayerData.Domain.state.url(id, in: paths.library).appending(component: "windows.plist"),
        paths.cache.appending(component: "system.db"),
        paths.placement(id),
      ]
      for file in rewrites { try write(file) }
      let plan = try paths.preview()
      for file in rewrites { try Data("updated".utf8).write(to: file, options: .atomic) }
      let (current, manager) = try plan.confirm { try paths.preview() }
      let left = try current.remove(android: false, holding: manager, removeInstance: { _, _, _ in },
        trash: { _ in }, clear: { _ in false })
      #expect(left.isEmpty)
      for file in rewrites { #expect(!files.fileExists(atPath: file.path)) }
    }
  }

  @Test func replacementsOutsideSystemDataRequireAnotherQuestion() throws {
    try home { paths, store, _ in
      let record = try store.create(release: nil)
      let key = String(repeating: "a", count: 32)
      let app = paths.launchers.appending(path: key + "/App.app/Contents")
      let id = try #require(PlayerData.launcherID(key))
      try write(app.appending(component: "Info.plist"), data: PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": id], format: .binary, options: 0))
      for file in [app.appending(component: "icon.icns"), paths.controls.appending(component: "com.app.json"),
        paths.gpu.appending(component: "pipeline"), paths.installers.appending(path: "app/part"),
        store.directory(record.id).appending(component: "userdata.img")] {
        try write(file)
        let plan = try paths.preview()
        try Data("more".utf8).write(to: file, options: .atomic)
        #expect(throws: PlayerData.Removal.Review.self) {
          try plan.confirm { try paths.preview() }
        }
      }
    }
  }

  @Test func aDeletedSaveNoLongerProtectsItsCache() throws {
    try home { paths, _, _ in
      let photo = paths.cache.appending(component: "photo.png")
      let other = paths.cache.appending(component: "other.png")
      let marks: Set = ["saved." + photo.path, "containsSaved." + paths.cache.path]
      try write(photo)
      try write(other)
      let plan = try paths.preview(saved: marks)
      #expect(plan.retainedMarks == marks)
      #expect(throws: PlayerData.Removal.Review.self) {
        try plan.confirm { try paths.preview(saved: marks.union(["saved." + other.path])) }
      }
      try files.removeItem(at: photo)
      let current = try paths.preview(saved: marks)
      #expect(current.retainedMarks.isEmpty)
      #expect(current.items.contains { $0.url.path == paths.cache.path })
      _ = try current.remove(android: false, removeInstance: { _, _, _ in }, trash: { _ in }, clear: { _ in false })
      #expect(!files.fileExists(atPath: paths.cache.path))
    }
  }

  @Test func recheckIncludesNestedFilesAndNewSaveChoices() throws {
    try home { paths, _, _ in
      let cache = paths.gpu.appending(component: "cache")
      try write(cache)
      let plan = try paths.preview()
      _ = try plan.confirm { try paths.preview() }
      #expect(throws: PlayerData.Removal.Review.self) {
        try plan.confirm { try paths.preview(saved: ["saved." + cache.path]) }
      }
      let photo = paths.gpu.appending(component: "new.png")
      try write(photo, data: Data())
      do {
        _ = try plan.confirm { try paths.preview() }
        Issue.record("Accepted a new file")
      } catch PlayerData.Removal.Review.changed(let changed) {
        #expect(changed?.path == photo.path)
      }
      #expect(files.fileExists(atPath: photo.path))
    }
  }

  @Test func savedFilesSurviveTwoRemovals() throws {
    try home { paths, _, _ in
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let photo = paths.cache.appending(component: "picture.png")
      try write(photo)
      defaults.setPersistentDomain(["saved.photo": true, "containsSaved.cache": true, "other": 4],
        forName: suite)
      for _ in 0..<2 {
        let marks = Set((defaults.persistentDomain(forName: suite) ?? [:]).keys)
        let plan = try paths.preview(saved: marks) {
          if $0.path == paths.cache.path { return "cache" }
          if $0.path == photo.path { return "photo" }
          return $0.path
        }
        _ = try plan.remove(android: false, removeInstance: { _, _, _ in }, trash: { _ in }) { _ in
          try plan.clearPreferences(suite, defaults: defaults, main: suite)
        }
        #expect(try Data(contentsOf: photo) == Data("keep".utf8))
        #expect(defaults.bool(forKey: "saved.photo"))
        #expect(defaults.object(forKey: "other") == nil)
      }
    }
  }

  @Test func aPendingUpdateStopsRemovalBeforeTheFirstMove() throws {
    try home { paths, store, _ in
      _ = try store.create(release: nil)
      _ = try store.create(release: nil)
      let layout = paths.controls.appending(component: "com.example.json")
      try write(layout)
      let plan = try paths.preview()
      var checked: [URL] = []
      do {
        _ = try plan.remove(android: true, checkInstance: { entry in
          checked.append(entry.folder)
          let state = InstanceState(kind: checked.count == 2 ? .pending : .none)
          try store.checkRemoval(entry, state: state)
          return state
        }, removeInstance: { _, _, _ in Issue.record("Moved an instance") },
          trash: { _ in Issue.record("Moved a layout") }, clear: { _ in Issue.record("Cleared settings"); return false })
        Issue.record("Did not offer to keep instances")
      } catch PlayerData.Removal.Review.keepInstances(let reason) {
        #expect(reason.contains("update is waiting"))
      }
      #expect(checked == plan.entries.map(\.folder))
      #expect(files.fileExists(atPath: layout.path))
    }
  }

  @Test func setAsideSettingsAreClearedBeforeMovingAndRestoredOnFailure() throws {
    try home { paths, store, _ in
      let record = try store.create(release: nil)
      try store.save(true, as: "localNetwork", of: record.id)
      let folder = try #require(try store.setAside(store.directory(record.id)))
      let plan = try paths.preview()
      let entry = try #require(plan.entries.first)
      #expect(plan.bytes(.android) == InstanceStorage.measure(entry, state: nil)?.total.allocated)
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let choice = "accessibilitySharing.\(record.id).\(UUID())"
      defaults.set("denied", forKey: choice)
      let left = try plan.remove(android: true, removeInstance: { entry, confirmed, manager in
        try store.remove(entry, state: { InstanceState(kind: .none) }, confirmed: confirmed,
          holding: manager, defaults: defaults) { url in
          #expect(url == folder)
          #expect(store.entries().first?.record?.settings.isEmpty == true)
          throw PlayerError("Trash unavailable")
        }
      }, trash: { _ in Issue.record("Bypassed instance removal") }, clear: { _ in
        try plan.clearPreferences(suite, defaults: defaults, main: suite)
      })
      #expect(defaults.string(forKey: choice) == "denied")
      #expect(left.contains { $0.contains("Trash unavailable") })
      #expect(store.entries().first?.record?.setting("localNetwork", as: Bool.self) == true)
    }
  }

  @Test func failedDatedMoveKeepsTheChoiceAfterRemovingTheCurrentCopy() throws {
    try home { paths, store, trash in
      let record = try store.create(release: nil)
      let current = store.directory(record.id)
      let dated = paths.instances.appending(path: "\(record.id) set aside 2026-12-24 10.30.00")
      try files.copyItem(at: current, to: dated)
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let choice = "accessibilitySharing.\(record.id).\(UUID())"
      defaults.set("denied", forKey: choice)
      let plan = try paths.preview()
      let left = try plan.remove(android: true) { entry, confirmed, manager in
        try store.remove(entry, state: { InstanceState(kind: .none) }, confirmed: confirmed,
          holding: manager, defaults: defaults) { folder in
          if entry.setAside != nil {
            #expect(files.fileExists(atPath: trash.path))
            throw PlayerError("Trash unavailable")
          }
          #expect(defaults.string(forKey: choice) == "denied")
          try files.moveItem(at: folder, to: trash)
          return trash
        }
      } trash: { _ in Issue.record("Unexpected move") } clear: { _ in
        try plan.clearPreferences(suite, defaults: defaults, main: suite)
      }
      #expect(left.count == 1 && left[0].contains("Trash unavailable"))
      #expect(!files.fileExists(atPath: current.path))
      #expect(files.fileExists(atPath: dated.path))
      #expect(plan.hasRemainingInstances)
      #expect(defaults.string(forKey: choice) == "denied")
    }
  }

  @Test func reportKeepsTheLockAndCannotUnlinkAnotherHoldersFile() throws {
    try home { paths, _, _ in
      let plan = try paths.preview()
      do {
        let exclusive = try plan.confirm { try paths.preview() }
        defer { withExtendedLifetime(exclusive) {} }
        #expect(throws: PlayerError.self) { try SessionLock(support: paths.support, shared: true) }
      }
      let held = try SessionLock(support: paths.support, shared: true)
      let second = try SessionLock(support: paths.support, shared: true)
      withExtendedLifetime(second) {
        #expect(!plan.finishRemoval(manager: held).isEmpty)
        #expect(files.fileExists(atPath: PlayerData.Support.manager.inFolder(paths.support).path))
      }
    }
  }

  @Test func malformedDatesAndFinderCopiesStayUntouched() throws {
    try home { paths, _, _ in
      for suffix in ["2026-02-30 12.00.00", "2026-02-28 12.00.00 copy"] {
        let name = UUID().uuidString + InstanceStore.setAsideMark + suffix
        try write(paths.instances.appending(component: name).appending(component: "photo.png"))
      }
      let plan = try paths.preview()
      #expect(plan.problems.count == 2 && plan.items.isEmpty)
      let left = try plan.remove(android: true, removeInstance: { _, _, _ in Issue.record("Moved copy") },
        trash: { _ in }, clear: { _ in false })
      #expect(left.count == 2)
      #expect(left.allSatisfy { $0.contains("folder name changed") && $0.contains("Android Runtime") })
      for name in try files.contentsOfDirectory(atPath: paths.instances.path) {
        let folder = paths.instances.appending(component: name)
        #expect(try files.contentsOfDirectory(atPath: folder.path) == ["photo.png"])
      }
    }
  }

  @Test(arguments: [InstanceStateTests.pending(attempts: 0), "state=damaged reason=replaced-disks current=3 previous=1"])
  func datedUpdatesNeedConsentForTheExactState(_ line: String) throws {
    try home { paths, store, trash in
      let record = try store.create(release: nil)
      let folder = try #require(try store.setAside(store.directory(record.id)))
      let plan = try paths.preview()
      let pending = try InstanceState(line: line)
      let changed = try InstanceState(line: InstanceStateTests.pending(attempts: 1))
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      func remove(_ confirmed: [URL: InstanceState]) throws -> [String] {
        try plan.remove(android: true, confirmed: confirmed, checkInstance: { entry in
          try store.checkRemoval(entry, state: pending)
          return pending
        }, removeInstance: { entry, state, manager in
          try store.remove(entry, state: { pending }, confirmed: state, holding: manager,
            defaults: defaults) { url in
            try files.moveItem(at: url, to: trash)
            return trash
          }
        }, trash: { _ in Issue.record("Bypassed instance removal") }, clear: { _ in false })
      }
      for consent in [[:], [folder: changed]] {
        do {
          _ = try remove(consent)
          Issue.record("Moved both versions without confirming the current state")
        } catch PlayerData.Removal.Review.waitingUpdates(let updates) {
          #expect(updates == [folder: pending])
        }
        #expect(files.fileExists(atPath: folder.path))
      }
      #expect(try remove([folder: pending]).isEmpty)
      #expect(files.fileExists(atPath: trash.path))
    }
  }

  @Test func aDifferentVolumeIsNotRemoved() throws {
    try home { paths, _, _ in
      let file = paths.cache.appending(component: "mounted")
      try write(file)
      let plan = try paths.preview()
      let item = try #require(plan.items.first)
      #expect(throws: PlayerError.self) {
        try plan.delete(item.contents, device: item.device ^ 1)
      }
      #expect(files.fileExists(atPath: file.path))
    }
  }
}
