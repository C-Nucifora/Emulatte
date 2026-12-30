import Foundation
import GameControls
import Testing
import TestSupport
import Synchronization

@testable import PlayerCore

@Suite(.serialized)
struct RecoveryNoticeTests {
  @Test func automaticReadsAndSeparateActionsReportOnlyOnce() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    let notices = Mutex<[String]>([])
    RecoveredSettings.onNotice { message, file in
      if file.pathComponents.contains(root.lastPathComponent) { notices.withLock { $0.append(message) } }
    }
    defer {
      RecoveredSettings.onNotice(nil)
      defaults.removePersistentDomain(forName: suite)
      try? files.removeItem(at: root)
    }
    let key = InstancePreferences.clipboard
    defaults.set("damaged", forKey: key)
    defaults.set("damaged", forKey: InstancePreferences.notifications)
    try Data().write(to: root)
    func read(_ name: String = key) {
      _ = InstancePreferences.sharing(name, defaults: defaults, support: root)
    }
    for _ in 0..<5 { read() }
    #expect(notices.withLock { $0.count } == 1)
    for _ in 0..<2 {
      RecoveredSettings.withUserAction {
        read()
        let saved = RecoveredSettings.withUserAction {
          InstancePreferences.setSharing(true, for: suite, key: key, defaults: defaults, support: root)
        }
        #expect(!saved)
      }
    }
    read()
    #expect(notices.withLock { $0.count } == 3)
    read(InstancePreferences.notifications)
    #expect(notices.withLock { $0.count } == 4)
    defaults.removeObject(forKey: key)
    read()
    defaults.set("damaged", forKey: key)
    read()
    #expect(notices.withLock { $0.count } == 5)
    try files.removeItem(at: root)
    try PlayerPaths.privateDirectory(root)
    let folder = RecoveredSettings.folder(in: root)
    try Data().write(to: folder)
    read()
    read()
    #expect(notices.withLock { $0.count } == 6)
    try files.removeItem(at: folder)
    read()
    read()
    #expect(notices.withLock { $0.count } == 7)
    try files.removeItem(at: folder)
    try Data().write(to: folder)
    read()
    #expect(notices.withLock { $0.count } == 8)
  }

  @Test func eachSettingReportsOnceAndSuppressedCausesCanSurfaceLater() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let notices = Mutex<[String]>([])
    func save(_ key: String) {
      RecoveredSettings.preserve(Data([1]), record: key, message: key, support: root)
    }
    try Data().write(to: root)
    save("launcherApps") // No listener yet.
    RecoveredSettings.onNotice { message, file in
      if file.pathComponents.contains(root.lastPathComponent) { notices.withLock { $0.append(message) } }
    }
    defer { RecoveredSettings.onNotice(nil) }
    save("launcherApps")
    #expect(notices.withLock { $0.count } == 1)
    try RecoveredSettings.withUserAction {
      save("launcherApps")
      save("runtimeConfiguration")
      RecoveredSettings.withUserAction { save("runtimeConfiguration") }
      #expect(notices.withLock { $0.count } == 3)
      try files.removeItem(at: root)
      try PlayerPaths.privateDirectory(root)
      try Data().write(to: RecoveredSettings.folder(in: root))
      save("runtimeConfiguration")
    }
    #expect(notices.withLock { $0.count } == 3)
    save("runtimeConfiguration")
    save("runtimeConfiguration")
    #expect(notices.withLock { $0.count } == 4)
  }
  @Test func aSuccessfulRetryReportsTheResetInTheSameAction() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let notices = Mutex<[String]>([])
    RecoveredSettings.onNotice { message, file in
      if file.pathComponents.contains(root.lastPathComponent) { notices.withLock { $0.append(message) } }
    }
    defer { RecoveredSettings.onNotice(nil) }
    func save() -> URL? {
      RecoveredSettings.preserve(Data([1]), record: "runtimeConfiguration", message: "", support: root)
    }
    try RecoveredSettings.withUserAction {
      try Data().write(to: root)
      #expect(save() == nil)
      try files.removeItem(at: root)
      #expect(save() != nil)
      #expect(save() != nil)
    }
    let messages = notices.withLock { $0 }
    #expect(messages.count == 2)
    #expect(messages.first?.contains("couldn’t save a copy") == true)
    #expect(messages.last?.contains("Your previous settings are in Recovered Settings.") == true)
  }

  enum Replacement: CaseIterable { case missing, other, saved }

  @Test(arguments: Replacement.allCases)
  func failedReplacementRestoresOnlyToAnEmptyPath(_ replacement: Replacement) throws {
    let conflict = replacement != .missing
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let store = InstanceStore(support: root)
    let id = try store.create(release: nil).id
    let folder = store.directory(id)
    let file = folder.appending(path: InstanceRecord.fileName)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(RecoveredSettings.valueBytes + 1))
    try handle.close()
    var original = stat()
    try #require(lstat(file.path, &original) == 0)
    let notices = Mutex(0)
    RecoveredSettings.onNotice { _, url in
      if url.pathComponents.contains(root.lastPathComponent) { notices.withLock { $0 += 1 } }
    }
    defer { RecoveredSettings.onNotice(nil) }
    let failure = #expect(throws: (any Error).self) {
      _ = try InstanceRecord.update(in: folder, recoveringIn: root, writeReplacement: { record, folder in
        #expect(!files.fileExists(atPath: file.path))
        if replacement == .saved {
          try record.write(in: folder)
          throw POSIXError(.EPERM)
        }
        if replacement == .other { try Data([7]).write(to: file) }
        throw POSIXError(.ENOSPC)
      }) { try $0.set(true, for: "camera") }
    }
    #expect(notices.withLock { $0 } == 0)
    let copies = try files.contentsOfDirectory(
      at: RecoveredSettings.folder(in: root), includingPropertiesForKeys: nil)
    if conflict {
      let message = try #require((failure as? PlayerError)?.message)
      #expect(message.contains("Go > Go to Folder…"))
      #expect(message.hasSuffix("\n" + RecoveredSettings.folder(in: root).path))
      if replacement == .saved {
        #expect(message.contains("saved the new Instance.json"))
        #expect(message.contains("renamed this instance “Android” and reset its other settings and release details."))
        #expect(message.contains("Your Android apps and data are still there."))
        #expect(!message.contains("couldn’t restore"))
        #expect(store.setting("camera", of: id, fallback: false))
      } else {
        #expect(message.contains("couldn’t restore Instance.json"))
        #expect(!message.contains("renamed this instance"))
        #expect(try Data(contentsOf: file) == Data([7]))
      }
      #expect(copies.count == 1)
    } else {
      #expect((failure as? POSIXError)?.code == .ENOSPC)
      #expect(copies.isEmpty)
    }
    let restored = conflict ? try #require(copies.first) : file
    var actual = stat()
    try #require(lstat(restored.path, &actual) == 0)
    #expect(actual.st_dev == original.st_dev && actual.st_ino == original.st_ino)
    if !conflict {
      try store.save(true, as: "camera", of: id)
      #expect(store.setting("camera", of: id, fallback: false))
    }
  }

  @Test(arguments: [16, 176, 177, 223])
  func recoveringControlsUsesTheProfileLimitAndRollsBackAFailedSave(_ length: Int) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    try PlayerPaths.privateDirectory(root)
    let package = "org." + String(repeating: "a", count: length - 4)
    let source = root.appending(path: package + ".json")
    let record = "Controls." + package
    let original = Data(repeating: 32, count: (1 << 20) + 1)
    try original.dropLast().write(to: source)
    #expect(try !RecoveredSettings.moveLargeFile(source, record: record, support: root))
    try original.write(to: source)
    #expect(throws: POSIXError.self) {
      try RecoveredSettings.moveLargeFile(
        source, record: record, support: root, replace: { throw POSIXError(.ENOSPC) })
    }
    #expect(try Data(contentsOf: source) == original)
    let replacement = Data("updated".utf8)
    let moved = try RecoveredSettings.moveLargeFile(
      source, record: record, support: root, replace: { try replacement.write(to: source) })
    #expect(moved)
    #expect(try Data(contentsOf: source) == replacement)
    let copies = try files.contentsOfDirectory(
      at: RecoveredSettings.folder(in: root), includingPropertiesForKeys: nil)
    #expect(copies.count == 1)
    let copy = try #require(copies.first)
    #expect(try Data(contentsOf: copy) == original)
    #expect(RecoveredSettings.managed(copy) != nil)
    #expect(copy.lastPathComponent.utf8.count <= 255)
    #expect(copy.lastPathComponent.hasPrefix(record + "-") == (length <= 176))
    if length == 223 {
      #expect(copy.lastPathComponent.hasPrefix("Controls.~885f0b042d7565a1acc26c405fa4f79c-"))
    }
  }

  @Test(arguments: [176, 177, 223])
  func longControlNamesKeepSeparateCopies(_ length: Int) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let prefix = "Controls.org." + String(repeating: "a", count: length - 5)
    func save(_ value: Any, as record: String) throws -> URL {
      try #require(RecoveredSettings.preserve(value, record: record, message: "", support: root))
    }
    let first = try save(Data([0]), as: prefix + "a")
    let other = try save(Data([0]), as: prefix + "b")
    #expect(first.lastPathComponent != other.lastPathComponent)
    let original = try #require(RecoveredSettings.managed(first))
    let again = try save(Data([0]), as: prefix + "a")
    let repeated = try #require(RecoveredSettings.managed(again))
    #expect(again.lastPathComponent == first.lastPathComponent)
    #expect(repeated.st_dev == original.st_dev && repeated.st_ino == original.st_ino)
    #expect(try files.contentsOfDirectory(atPath: RecoveredSettings.folder(in: root).path).count == 2)
    let plist = try save("damaged", as: prefix + "a")
    #expect(RecoveredSettings.managed(plist) != nil)
    for byte in UInt8(1)...3 { _ = try save(Data([byte]), as: prefix + "a") }
    #expect(try files.contentsOfDirectory(atPath: RecoveredSettings.folder(in: root).path).count == 5)
    #expect(try Data(contentsOf: other) == Data([0]))
  }

  @Test func compactControlNamesCannotBeSuppliedAsRecords() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let key = "Controls.~" + String(repeating: "a", count: 32)
    let tail = "-" + String(repeating: "B", count: 64) + ".json"
    #expect(!RecoveredSettings.owns(key.dropLast() + tail))
    #expect(!RecoveredSettings.owns(key.dropLast() + "g" + tail))
    #expect(!RecoveredSettings.owns(key + "-" + String(repeating: "Ｂ", count: 64) + ".json"))
    for invalid in [key, "Controls.bad.." + String(repeating: "a", count: 223)] {
      #expect(RecoveredSettings.preserve(Data([1]), record: invalid, message: "", support: root) == nil)
    }
  }

  @Test func instanceMoveFailuresAppearOnlyInTheSaveError() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let store = InstanceStore(support: root)
    let id = try store.create(release: nil).id
    let source = store.directory(id).appending(path: InstanceRecord.fileName)
    let handle = try FileHandle(forWritingTo: source)
    try handle.truncate(atOffset: UInt64(RecoveredSettings.valueBytes + 1))
    try handle.close()
    let notices = Mutex<[String]>([])
    RecoveredSettings.onNotice { message, file in
      if file.pathComponents.contains(root.lastPathComponent) { notices.withLock { $0.append(message) } }
    }
    defer { RecoveredSettings.onNotice(nil) }
    let folder = RecoveredSettings.folder(in: root)
    try Data().write(to: folder)
    let failure = #expect(throws: PlayerError.self) { try store.save(true, as: "camera", of: id) }
    #expect(failure?.message.contains("couldn’t move") == true)
    #expect(notices.withLock { $0.isEmpty })

    try files.removeItem(at: folder)
    let moved = try RecoveredSettings.moveLargeFile(
      source, record: "Instance." + id.uuidString, support: root,
      updateAttributes: { _ in throw POSIXError(.EPERM) })
    #expect(moved)
    #expect(try files.contentsOfDirectory(atPath: folder.path).count == 1)
    let messages = notices.withLock { $0 }
    #expect(messages.count == 1)
    #expect(messages.first?.contains("date or permissions") == true)
  }

  @Test(arguments: [true, false])
  func fullDiskDuringWriteLeavesOriginalAndReportsWhy(oversized: Bool) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let notices = Mutex<[String]>([])
    RecoveredSettings.onNotice { message, file in
      if file.pathComponents.contains(root.lastPathComponent) { notices.withLock { $0.append(message) } }
    }
    defer { RecoveredSettings.onNotice(nil) }
    let data = Data(count: oversized ? RecoveredSettings.valueBytes + 1 : 2)
    var checked = false
    var attempted = false
    let copy = RecoveredSettings.preserve(
      data, record: "runtimeConfiguration", message: "", support: root,
      available: { _ in
        checked = true
        return data.count + RecoveredSettings.reserve
      },
      write: { file, bytes in
        #expect(checked == oversized)
        attempted = true
        try file.write(contentsOf: bytes.prefix(1))
        throw POSIXError(.ENOSPC)
      })
    #expect(attempted)
    #expect(copy == nil)
    let folder = RecoveredSettings.folder(in: root)
    #expect(try files.contentsOfDirectory(atPath: folder.path).isEmpty)
    let messages = notices.withLock { $0 }
    #expect(messages.count == 1)
    #expect(messages.first?.hasSuffix(
      "Your original settings are still there. This Mac’s disk is full. Free up space and try again.") == true)
  }

  @Test func unavailableCapacityStopsAnOversizedCopyBeforeWriting() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let notices = Mutex<[String]>([])
    RecoveredSettings.onNotice { message, file in
      if file.pathComponents.contains(root.lastPathComponent) { notices.withLock { $0.append(message) } }
    }
    defer { RecoveredSettings.onNotice(nil) }
    let copy = RecoveredSettings.preserve(
      Data(count: RecoveredSettings.valueBytes + 1), record: "runtimeConfiguration",
      message: "", support: root, available: { _ in throw CocoaError(.fileReadUnknown) },
      write: { _, _ in Issue.record("Wrote without checking free space") })
    #expect(copy == nil)
    let messages = notices.withLock { $0 }
    #expect(messages.count == 1)
    #expect(messages.first?.hasSuffix(
      "Emulatte couldn’t read how much space is free on this Mac. Try again.") == true)
  }
}

@Suite(.offSwiftThreads)
struct RecoveredSettingsTests {
  enum Draft: CaseIterable { case missing, shared, identical, damaged, damagedLater }

  @MainActor
  @Test(arguments: Draft.allCases, [false, true])
  func forcedCloseKeepsBothEditors(draft: Draft, reversed: Bool) async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    try PlayerPaths.privateDirectory(root)
    let package = "org.example.game"
    let profiles = ProfileStore(folder: root.appending(path: "Controls"))
    let drafts = ProfileStore(folder: profiles.folder.appending(path: "Drafts"))
    let recovery = RecoveredSettings.ControlDrafts(in: root)
    let files = ProfileFiles(
      package: package, title: "Game", profiles: profiles, drafts: drafts, recovery: recovery)
    let saved = ControlProfile(name: "Saved")
    try await files.save(saved)
    let url = drafts.folder.appending(component: package + ".json")
    let damage = Data("damaged".utf8)
    if draft != .missing { try await files.keepDraft(ControlProfile(name: "Original"), replacing: nil) }
    if draft == .damaged { try damage.write(to: url) }
    let a = ProfileDocument(files: files, contents: await files.openEditor())
    let b = ProfileDocument(files: files, contents: await files.openEditor())
    if draft == .damagedLater { try damage.write(to: url) }
    let at = ControlPoint(x: 0.4, y: 0.6)
    let tap = Control.make(.tap, id: "fire", at: at)
    let macro = Control.make(.macro, id: "dash", at: at)
    a.history.change(to: ControlProfile(name: "Game", controls: [tap]))
    b.history.change(to: ControlProfile(name: "Game", controls: [draft == .identical ? tap : macro]))
    let (first, second) = reversed ? (b, a) : (a, b)
    try await first.keepUnsavedChanges()
    try await second.keepUnsavedChanges()
    let reopened = await files.openEditor()
    #expect(reopened.saved?.profile == saved)
    let folder = RecoveredSettings.folder(in: root)
    if draft == .identical {
      #expect(reopened.draft?.profile == first.history.current && reopened.problem == nil)
      #expect(reopened.recoveredDrafts.isEmpty)
      #expect(!manager.fileExists(atPath: folder.path))
      return
    }
    #expect(recovery.copies(for: "org.example").isEmpty)
    let copies = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      .map(ProfileStore.read)
    #expect(copies.contains(second.history.current))
    if draft == .damaged || draft == .damagedLater {
      #expect(try Data(contentsOf: url) == damage)
      #expect(copies.count == 2 && copies.contains(first.history.current))
    } else {
      #expect(reopened.draft?.profile == first.history.current && copies.count == 1)
    }
    let editor = ProfileDocument(files: files, contents: reopened)
    #expect(editor.recoveredDrafts.count == copies.count)
    let prior = editor.history.current
    let item = try #require(try editor.recoveredDrafts.first {
      try ProfileStore.read(from: $0.url) == second.history.current
    })
    editor.recover(item)
    let imported = await editor.pending?.value
    #expect(imported == true && editor.history.current == second.history.current)
    #expect(try profiles.userProfile(for: package) == saved)
    editor.history.undo()
    #expect(editor.history.current == prior)
  }

  @Test(arguments: [true, false])
  func aChangedRecoveredDraftRequiresAFreshListing(replace: Bool) async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    let package = "org.example.game"
    let recovery = RecoveredSettings.ControlDrafts(in: root)
    let files = ProfileFiles(
      package: package, title: "Game", profiles: ProfileStore(folder: root.appending(path: "Controls")),
      drafts: ProfileStore(folder: root.appending(path: "Drafts")), recovery: recovery)
    try recovery.save(ControlProfile(name: "First").fileData(), for: package)
    let url = try #require(recovery.copies(for: package).first?.url)
    // Keep both modification dates in one second, ahead of the file's change time.
    let second = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 60)
    try manager.setAttributes([.modificationDate: second], ofItemAtPath: url.path)
    let listed = try #require((await files.openEditor()).recoveredDrafts.first)
    let updated = try ControlProfile(name: "Other").fileData()
    try updated.write(to: url, options: replace ? .atomic : [])
    let date = replace ? second : second.addingTimeInterval(0.5)
    try manager.setAttributes([.modificationDate: date, .posixPermissions: 0o600], ofItemAtPath: url.path)
    await #expect(throws: CocoaError.self) { try await files.readDraft(listed) }
    let fresh = try #require((await files.openEditor()).recoveredDrafts.first)
    #expect(try await files.readDraft(fresh).name == "Other")
  }

  @Test func concurrentWindowClosesKeepEveryDistinctLayout() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    try PlayerPaths.privateDirectory(root)
    let package = "org.example.game"
    let recovery = RecoveredSettings.ControlDrafts(in: root)
    let profiles = ProfileStore(folder: root.appending(path: "Controls"))
    let drafts = ProfileStore(folder: profiles.folder.appending(path: "Drafts"))
    let files = ProfileFiles(
      package: package, title: "Game", profiles: profiles, drafts: drafts, recovery: recovery)
    try await files.save(ControlProfile(name: "Saved"))
    try await files.keepDraft(ControlProfile(name: "Original"), replacing: nil)
    let opened = try #require(try drafts.openProfile(for: package))
    let names = ["A", "B", "C", "A", "B", "C"]
    try await withThrowingTaskGroup(of: Void.self) { group in
      for name in names {
        group.addTask { try await files.keepDraft(ControlProfile(name: name), replacing: opened) }
      }
      try await group.waitForAll()
    }
    let result = await files.openEditor()
    let primary = try #require(result.draft?.profile.name)
    let others = try result.recoveredDrafts.map { try ProfileStore.read(from: $0.url).name }
    #expect(([primary] + others).sorted() == ["A", "B", "C"])
    #expect(result.saved?.profile.name == "Saved")
  }

  @Test(arguments: [16, 179, 180, 223])
  func recoveredDraftsKeepTheirPackageAndRotationLimit(_ length: Int) async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    let package = "org." + String(repeating: "a", count: length - 4)
    let other = String(package.dropLast()) + "b"
    let recovery = RecoveredSettings.ControlDrafts(in: root)
    let files = ProfileFiles(
      package: package, title: "Game", profiles: ProfileStore(folder: root.appending(path: "Controls")),
      drafts: ProfileStore(folder: root.appending(path: "Drafts")), recovery: recovery)
    #expect(recovery.copies(for: package).isEmpty && !manager.fileExists(atPath: root.path))
    let original = try ControlProfile(name: "Other").fileData()
    try recovery.save(original, for: other)
    for index in 1...5 {
      let data = try ControlProfile(name: "Copy \(index)").fileData()
      try recovery.save(data, for: package)
      try recovery.save(data, for: package)
    }
    let copies = recovery.copies(for: package)
    #expect(copies.count == 4)
    #expect(recovery.copies(for: other).count == 1)
    let copy = try #require(copies.first)
    #expect(copy.url.lastPathComponent.hasPrefix("Draft." + package + "-") == (length <= 179))
    if length == 223 {
      #expect(copy.url.lastPathComponent.hasPrefix("Draft.~71d3c678b38a2f42a8f6ef3d3c8e1bdf-"))
    }
    let loaded = try await files.readDraft(copy)
    #expect(loaded.name.hasPrefix("Copy "))
    try manager.removeItem(at: copy.url)
    await #expect(throws: CocoaError.self) { try await files.readDraft(copy) }
    #expect(recovery.copies(for: package).count == 3)
    #expect(!RecoveredSettings.owns(copy.url.deletingPathExtension().lastPathComponent + ".plist"))
  }

  @Test(arguments: ["org.example.game", "org." + String(repeating: "a", count: 219)])
  func exportLeavesOtherGamesRecoveredDraftsAlone(_ package: String) async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    let recovery = RecoveredSettings.ControlDrafts(in: root)
    let files = ProfileFiles(
      package: "org.example.other", title: "Other", profiles: ProfileStore(folder: root.appending(path: "Controls")),
      drafts: ProfileStore(folder: root.appending(path: "Drafts")), recovery: recovery)
    let original = try ControlProfile(name: "Original").fileData()
    try recovery.save(original, for: package)
    let copy = try #require(recovery.copies(for: package).first?.url)
    let alias = root.appending(path: "Alias")
    try manager.createSymbolicLink(at: alias, withDestinationURL: copy.deletingLastPathComponent())
    let exported = ControlProfile(name: "Other")
    let name = copy.lastPathComponent
    let controls = name.replacingOccurrences(of: "Draft.", with: "Controls.")
    for url in [copy, alias.appending(component: name), alias.appending(component: name.uppercased()),
                alias.appending(component: controls)] {
      await #expect(throws: ProfileStoreError.exportToProfile) {
        try await files.export(exported, to: url)
      }
    }
    #expect(try Data(contentsOf: copy) == original)
    let backup = root.appending(component: copy.lastPathComponent)
    try await files.export(exported, to: backup)
    #expect(try ProfileStore.read(from: backup) == exported)
    let ordinary = alias.appending(component: "My Backup.json")
    try await files.export(exported, to: ordinary)
    #expect(try ProfileStore.read(from: ordinary) == exported)
  }

  @Test func recoveryMessagesExplainWhatToDo() {
    for (bytes, rounded) in [
      (1, "1 MB"), (1_000_001, "2 MB"), (999_000_000, "999 MB"),
      (999_000_001, "1 GB"), (1_000_000_000, "1 GB"), (1_000_000_001, "2 GB"),
    ] {
      #expect(RecoveredSettings.copyFailure(RecoveredSettings.RecoveryError.space(bytes)).contains(rounded))
    }
    let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                          userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC) as NSError])
    for error in [wrapped, CocoaError(.fileWriteOutOfSpace) as NSError] {
      #expect(RecoveredSettings.copyFailure(error).contains("This Mac’s disk is full."))
    }
    let unknown = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                          userInfo: [NSLocalizedDescriptionKey: "System error text"])
    #expect(RecoveredSettings.copyFailure(unknown) == "Check the folder’s permissions in Finder and try again.")
    #expect(RecoveredSettings.moveReason(unknown) == RecoveredSettings.copyFailure(unknown))
    let reason = RecoveredSettings.moveReason(POSIXError(.EXDEV))
    #expect(reason.contains("different volumes"))
    let reset = RecoveredSettings.moveMessage(for: URL(filePath: "/Instance.json"))
    #expect(reset.contains("“Android”") && reset.contains("settings and release details"))
  }

  @Test func recoveryIsPrivateAndKeepsOnlyFourDistinctCopies() throws {
    let support = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: support) }
    func save(_ byte: UInt8, key: String = "runtimeConfiguration") throws -> URL {
      try #require(RecoveredSettings.preserve(Data([byte]), record: key, message: "", support: support))
    }
    func mode(_ url: URL) throws -> Int? {
      try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }
    let first = try save(1)
    let folder = support.appending(path: "Recovered Settings")
    #expect(first.deletingLastPathComponent().path == folder.path)
    #expect(try mode(folder) == 0o700)
    #expect(try mode(first) == 0o600)
    #expect(try save(1).lastPathComponent == first.lastPathComponent)
    try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: first.path)
    let other = try save(1, key: "locationChoices")
    for i in UInt8(2)...5 { _ = try save(i) }
    #expect(!files.fileExists(atPath: first.path))
    #expect(try Data(contentsOf: other) == Data([1]))
    #expect(try files.contentsOfDirectory(atPath: folder.path).count == 5)
  }

  @Test func runtimeBackupPrecedesReplacement() throws {
    let id = UUID().uuidString
    let support = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: id)
    let defaults = try #require(testDefaults(suiteName: id))
    defer {
      defaults.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: support)
    }
    var bytes = Data("123".utf8)
    bytes.append(Data(repeating: 32, count: (64 << 10) - bytes.count))
    func read() -> SavedRecord<Int> {
      .json("runtimeConfiguration", defaults: defaults, message: "", bytes: 64 << 10, support: support)
    }
    defaults.set(bytes, forKey: "runtimeConfiguration")
    guard case .valid(123) = read() else { Issue.record("Refused an in-budget record"); return }
    bytes.append(32)
    defaults.set(bytes, forKey: "runtimeConfiguration")
    guard case .damaged(true) = read() else { Issue.record("Missing backup"); return }
    let folder = support.appending(path: "Recovered Settings")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    #expect(files.count == 1)
    let backup = try #require(files.first)
    #expect(try Data(contentsOf: backup) == bytes)
  }

  @Test func ledgerByteBoundary() throws {
    let value = String(repeating: "x", count: (32 << 20) - 2)
    let data = try SavedRecord<String>.ledgerData(value)
    #expect(data.count == 32 << 20)
    #expect(throws: JSONScan.Failure.tooLarge) { try SavedRecord<String>.ledgerData(value + "x") }
  }

  @Test(arguments: [4_096, 8_192, 131_074])
  func smallRecordsLegacyControlsAndLedgerValues(_ count: Int) throws {
    let prefix = "[" + String(repeating: "0,", count: count - 2)
    try JSONScan.read(Data((prefix + "0]").utf8), maxValues: count)
    #expect(throws: JSONScan.Failure.tooLarge) {
      try JSONScan.read(Data((prefix + "0,0]").utf8), maxValues: count)
    }
  }

  @Test func countLedgerAssociationsAcrossOwners() throws {
    let entries = Array(repeating: "a", count: 32_768)
    let ledger = ["one": entries, "two": entries]
    _ = try SavedRecord<[String: [String]]>.ledgerData(ledger)
    #expect(throws: JSONScan.Failure.tooLarge) {
      try SavedRecord<[String: [String]]>.ledgerData(ledger.merging(["three": ["a"]]) { $1 })
    }
  }

  @Test func failedPreservationForbidsReplacement() throws {
    let id = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: id))
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: id)
    defer {
      defaults.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: root)
    }
    try Data().write(to: root)
    defaults.set("damaged", forKey: "runtimeConfiguration")
    let result = SavedRecord<Int>.json(
      "runtimeConfiguration", defaults: defaults, message: "", bytes: 64 << 10, support: root)
    #expect(!result.canReplace)
    #expect(defaults.string(forKey: "runtimeConfiguration") == "damaged")
  }
}

extension RecoveredSettingsTests {
  @Test func unsafeBackupsAndInterruptedPublicationDoNotBlockSaving() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: root) }
    func save() throws -> URL {
      try #require(RecoveredSettings.preserve(Data([1]), record: "runtimeConfiguration", message: "", support: root))
    }
    let first = try save()
    let folder = first.deletingLastPathComponent()
    try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: first.path)
    let second = try save()
    #expect(first != second)
    try files.removeItem(at: second)
    try files.createSymbolicLink(at: second, withDestinationURL: first)
    let third = try save()
    #expect(second != third)
    try files.linkItem(at: third, to: root.appending(path: "other"))
    let fourth = try save()
    #expect(third != fourth)
    let temporary = folder.appending(path: "." + UUID().uuidString)
    try files.linkItem(at: fourth, to: temporary)
    #expect(try save().lastPathComponent == fourth.lastPathComponent)
    #expect(!files.fileExists(atPath: temporary.path))
    #expect(try files.destinationOfSymbolicLink(atPath: second.path) == first.path)
  }

  @Test func oversizedPreferencesNeedRoomOnlyForTheirFirstCopy() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data(count: RecoveredSettings.valueBytes + 1)
    func save(_ free: Int) -> URL? {
      RecoveredSettings.preserve(data, record: "runtimeConfiguration", message: "", support: root, available: { _ in free })
    }
    let needed = data.count + RecoveredSettings.reserve
    #expect(save(needed - 1) == nil)
    let saved = try #require(save(needed))
    #expect(save(0)?.lastPathComponent == saved.lastPathComponent)
    #expect(try Data(contentsOf: saved) == data)
  }

  @Test(arguments: [true, false])
  func aFullFolderMakesRoomForTheNewChoice(own: Bool) throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: root) }
    let folder = PlayerData.Support.recovered.inFolder(root)
    try PlayerPaths.privateDirectory(root)
    try PlayerPaths.privateDirectory(folder)
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
    var old: [URL] = []
    for i in 0..<RecoveredSettings.fileCount {
      let key = own && i >= 124 ? "runtimeConfiguration" : "accessibilitySharing.attached." + UUID().uuidString
      let token = String(repeating: "0", count: 60) + String(format: "%04d", i)
      let url = folder.appending(component: key + "-" + token + ".json")
      try Data([0]).write(to: url)
      try files.setAttributes([.posixPermissions: 0o600, .modificationDate: Date(timeIntervalSince1970: Double(i))],
                              ofItemAtPath: url.path)
      old.append(url)
      try Data([4]).write(to: folder.appending(component: "personal-\(i).json"))
    }
    let saved = try #require(RecoveredSettings.preserve(
      Data([1]), record: "runtimeConfiguration", message: "", support: root))
    #expect(try Data(contentsOf: saved) == Data([1]))
    #expect(try files.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
    #expect(old.filter { !files.fileExists(atPath: $0.path) } == [old[own ? 124 : 0]])
    #expect(try files.contentsOfDirectory(atPath: folder.path).count == 256)
  }

  @Test(arguments: [true, false])
  func aFullFolderKeepsTwoCopiesWhenPossible(onlySingletons: Bool) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let folder = RecoveredSettings.folder(in: root)
    try PlayerPaths.privateDirectory(root)
    try PlayerPaths.privateDirectory(folder)
    var old: [URL] = []
    // Either 128 singletons or 100 singletons and 14 older pairs.
    var key = ""
    for i in 0..<RecoveredSettings.fileCount {
      if onlySingletons || i < 100 || i.isMultiple(of: 2) {
        key = "accessibilitySharing.attached." + UUID().uuidString
      }
      let url = folder.appending(component: key + "-" + String(repeating: "0", count: 61)
        + String(format: "%03d", i) + ".json")
      try Data([1]).write(to: url)
      try files.setAttributes([.posixPermissions: 0o600, .modificationDate: Date(timeIntervalSince1970: Double(i))],
                              ofItemAtPath: url.path)
      old.append(url)
    }
    func save(_ byte: UInt8) throws -> URL {
      try #require(RecoveredSettings.preserve(
        Data([byte]), record: "runtimeConfiguration", message: "", support: root))
    }
    let first = try save(2)
    let second = try save(3)
    #expect(try Data(contentsOf: second) == Data([3]))
    #expect(files.fileExists(atPath: first.path) == !onlySingletons)
    let lost = old.filter { !files.fileExists(atPath: $0.path) }
    #expect(lost == (onlySingletons ? [old[0]] : [old[100], old[102]]))
    #expect(try files.contentsOfDirectory(atPath: folder.path).count == RecoveredSettings.fileCount)
  }

  @Test func bytePressureSkipsLargeFilesAndPrefersSurplusCopies() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    // Distinct dates after ctime keep the free large file first even on a coarse clock.
    let base = Date.now.addingTimeInterval(60)
    func save(_ record: String, _ byte: UInt8, size: Int) throws -> URL {
      let url = try #require(RecoveredSettings.preserve(
        Data([byte]), record: record, message: "", support: root))
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(size))
      try handle.close()
      try files.setAttributes([.modificationDate: base.addingTimeInterval(Double(byte))],
                              ofItemAtPath: url.path)
      return url
    }
    let limit = RecoveredSettings.valueBytes
    let key = "runtimeConfiguration"
    let large = try save(key, 1, size: limit + 1)
    let single = try save("launcherApps", 2, size: limit)
    let oldest = try save(key, 3, size: limit)
    let newer = try save(key, 4, size: limit)
    let pair = try save("testRuntimeConfiguration", 5, size: limit)
    let fresh = try #require(RecoveredSettings.preserve(
      Data([6]), record: "testRuntimeConfiguration", message: "", support: root))
    #expect(!files.fileExists(atPath: oldest.path))
    for kept in [large, single, newer, pair, fresh] { #expect(files.fileExists(atPath: kept.path)) }
  }

  @Test(arguments: [true, false])
  func aNewlyMovedRecordSurvivesTheNextRotation(metadataFailure: Bool) throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: root) }
    let key = "Instance." + UUID().uuidString
    func save(_ byte: UInt8) throws -> URL {
      try #require(RecoveredSettings.preserve(Data([byte]), record: key, message: "", support: root))
    }
    for byte in UInt8(1)...4 {
      let copy = try save(byte)
      try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100 + Double(byte))],
                              ofItemAtPath: copy.path)
    }
    let source = root.appending(component: InstanceRecord.fileName)
    try Data().write(to: source)
    let handle = try FileHandle(forWritingTo: source)
    try handle.truncate(atOffset: UInt64(RecoveredSettings.valueBytes + 1))
    try handle.close()
    try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1), .posixPermissions: 0o600],
                            ofItemAtPath: source.path)
    if metadataFailure {
      let moved = try RecoveredSettings.moveLargeFile(
        source, record: key, support: root, updateAttributes: { _ in throw POSIXError(.EPERM) })
      #expect(moved)
    } else {
      #expect(try RecoveredSettings.moveLargeFile(source, record: key, support: root))
    }
    _ = try save(5)
    let folder = RecoveredSettings.folder(in: root)
    let copies = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
    #expect(copies.count == 4)
    let sizes = try copies.map { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
    #expect(sizes.contains(RecoveredSettings.valueBytes + 1))
  }

  @Test func fullByteBudgetEvictsTheOldestCopy() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var old: [URL] = []
    for i in 0..<4 {
      let key = "accessibilitySharing.attached." + UUID().uuidString
      let url = try #require(RecoveredSettings.preserve(Data([0]), record: key, message: "", support: root))
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(RecoveredSettings.valueBytes))
      try handle.close()
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(i))],
                                            ofItemAtPath: url.path)
      old.append(url)
    }
    let fresh = try #require(RecoveredSettings.preserve(
      Data([1]), record: "runtimeConfiguration", message: "", support: root))
    #expect(try Data(contentsOf: fresh) == Data([1]))
    #expect(old.filter { !FileManager.default.fileExists(atPath: $0.path) } == [old[0]])
  }
}

/// Equal timestamps exercise the filename tie-break on coarse clocks.
@Suite(.offSwiftThreads)
struct RecoveryRotationTests {
  private let limit = RecoveredSettings.valueBytes

  private struct Generator: RandomNumberGenerator {
    var seed: UInt64 = 42

    mutating func next() -> UInt64 {
      seed = seed &* 6364136223846793005 &+ 1442695040888963407
      return seed
    }
  }

  private func copies(_ sizes: [Int], records: [String]? = nil) -> [RecoveredSettings.Copy] {
    sizes.enumerated().map { index, size in
      var info = stat()
      info.st_size = off_t(size)
      let name = String(format: "%03d", index)
      return RecoveredSettings.Copy(url: URL(fileURLWithPath: "/" + name), info: info, record: records?[index] ?? name)
    }
  }

  private func removed(
    _ copies: [RecoveredSettings.Copy], record: String = "new", adding bytes: Int = 1, locked: Set<Int> = [],
    known: Set<Int> = []
  ) -> [Int] {
    func index(_ copy: RecoveredSettings.Copy) -> Int { Int(copy.url.lastPathComponent)! }
    var result: [Int] = []
    RecoveredSettings.prune(
      copies, record: record, adding: bytes,
      delete: { copy in
        result.append(index(copy))
        return !locked.contains(index(copy))
      }, locked: { known.contains(index($0)) })
    return result
  }

  @Test func aNewerThirdCopyGoesBeforeEitherCopyOfAnOlderPair() {
    let old = copies(Array(repeating: 50 << 20, count: 5), records: ["a", "a", "b", "b", "b"])
    #expect(removed(old, adding: 10 << 20) == [2])
  }

  @Test func oneRemovalSavesTheOnlyCopiesOfFortySettings() {
    let old = copies(Array(repeating: 1, count: 40) + Array(repeating: limit, count: 4))
    #expect(removed(old) == [40])
  }

  @Test func bytesDecideWhenBothLimitsAreExceeded() {
    let old = copies([0, limit + 1] + Array(repeating: 1, count: 122) + Array(repeating: limit, count: 4))
    #expect(removed(old) == [124])
  }

  @Test func zeroCountedBytesNeverPayForBytePressure() {
    let old = copies([0, limit + 1] + Array(repeating: limit, count: 4))
    #expect(removed(old, locked: [2, 3, 4, 5]) == [2, 3, 4, 5])
  }

  @Test func listingOrderDoesNotChooseBetweenCopies() {
    let old = copies([limit / 2, limit, limit, limit, limit])
    // A full copy must go first. The oldest half copy then clears the rest.
    var generator = Generator()
    for _ in 0..<20 {
      #expect(removed(old.shuffled(using: &generator), adding: limit) == [1, 0])
    }
  }

  @Test func noSmallerSetWouldFreeEnoughBytes() {
    // All settings have one copy, so every candidate is in the same floor.
    var generator = Generator()
    for _ in 0..<100 {
      let sizes = (0..<8).map { _ in Int.random(in: 1...limit, using: &generator) }
      let excess = sizes.reduce(limit, +) - RecoveredSettings.folderBytes
      let lost = removed(copies(sizes), adding: limit)
      #expect(lost.reduce(0) { $0 + sizes[$1] } >= excess)
      var minimum = sizes.count
      for mask in 0..<(1 << sizes.count) where mask.nonzeroBitCount < minimum {
        let freed = sizes.indices.reduce(0) { $0 + (mask & (1 << $1) == 0 ? 0 : sizes[$1]) }
        if freed >= excess { minimum = mask.nonzeroBitCount }
      }
      #expect(lost.count == minimum)
    }
  }
}

extension RecoveryRotationTests {
  @Test(arguments: [4, 2])
  func aLargeRemovalMakesTheEarlierSmallOnesUnnecessary(perSetting: Int) {
    let small = perSetting == 4 ? 29 * 4 : 20 * 2
    let sizes = Array(repeating: 4096, count: small) + Array(repeating: limit, count: 4)
    let records = (0..<small).map { String($0 / perSetting) } + ["a", "b", "c", "d"]
    let old = copies(sizes, records: records)
    let plan = RecoveredSettings.removalPlan(old, record: "new", adding: 1)
    #expect(plan.copies.count == (perSetting == 4 ? 88 : 21))
    #expect(removed(old) == [small])
  }

  @Test func spareTheNewerCopyWhenOnlyOneFits() {
    // Two files must go. The two pairs both lose a copy in the plan,
    // but the large file alone covers the byte excess.
    let sizes = Array(repeating: 1, count: 4) + Array(repeating: limit, count: 4)
      + Array(repeating: 0, count: 121)
    let records = ["a", "a", "b", "b"] + (4..<sizes.count).map(String.init)
    let old = copies(sizes, records: records)
    #expect(removed(old) == [0, 4])
    #expect(removed(old, locked: [4]) == [0, 4, 5])
  }

  @Test func aSettingWithNoCopyGetsOneBackFirst() {
    // Only one more file fits. The older setting has no surviving copy.
    let old = copies([1, 1], records: ["a", "b"])
    let plan = RecoveredSettings.RemovalPlan(
      copies: old, counts: ["a": 0, "b": 1], count: 127, total: 0)
    #expect(plan.needed().map(\.record) == ["b"])
  }

  @Test func anOldPairStaysWholeBeforeASettingKeepsFourCopies() {
    // Two files must go, and one has to be large. The pair is older than
    // all four copies of the other setting.
    let sizes = Array(repeating: 1, count: 6) + Array(repeating: limit, count: 4)
      + Array(repeating: 0, count: 119)
    let records = ["pair", "pair", "four", "four", "four", "four"]
      + (6..<sizes.count).map(String.init)
    #expect(removed(copies(sizes, records: records)) == [2, 6])
  }

  /// The rule before copies were spared. It is written out here so that a
  /// change to the product cannot move both sides. Lower indices are older.
  private func removedBeforeSparing(
    _ sizes: [Int], _ records: [String], record: String = "new", adding bytes: Int, locked: Set<Int> = []
  ) -> Set<Int> {
    var kept = Set(sizes.indices)
    var counts = [record: 1]
    for name in records { counts[name, default: 0] += 1 }
    func drop(_ index: Int) {
      kept.remove(index)
      counts[records[index], default: 0] -= 1
    }
    for index in sizes.indices where records[index] == record && !locked.contains(index) {
      if counts[record, default: 0] > 4 { drop(index) }
    }
    for floor in [2, 1, 0] {
      while true {
        let free = sizes.indices.filter {
          kept.contains($0) && !locked.contains($0) && counts[records[$0], default: 0] > floor
        }
        let excess = kept.reduce(bytes) { $0 + sizes[$1] } - RecoveredSettings.folderBytes
        let largest = free.map { sizes[$0] }.max() ?? 0
        if excess > 0, largest > 0 {
          drop(free.first { sizes[$0] >= min(excess, largest) }!)
        } else if kept.count >= RecoveredSettings.fileCount, let oldest = free.first {
          drop(oldest)
        } else {
          break
        }
      }
    }
    return Set(sizes.indices).subtracting(kept)
  }

  private func fits(_ sizes: [Int], without lost: Set<Int>, adding bytes: Int) -> Bool {
    let kept = sizes.indices.filter { !lost.contains($0) }
    return kept.count < RecoveredSettings.fileCount
      && kept.reduce(bytes) { $0 + sizes[$1] } <= RecoveredSettings.folderBytes
  }

  @Test func sparingOnlyKeepsMoreAndIgnoresListingOrder() {
    var generator = Generator()
    for _ in 0..<100 {
      var records: [String] = []
      for key in 0..<Int.random(in: 4...55, using: &generator) {
        let count = Int.random(in: 1...4, using: &generator)
        records += Array(repeating: String(key), count: count)
      }
      let sizes = records.map { _ in
        let maximum = Int.random(in: 0..<6, using: &generator) == 0 ? limit : 4096
        return Int.random(in: 0...maximum, using: &generator)
      }
      let old = copies(sizes, records: records)
      let bytes = Int.random(in: 1...limit, using: &generator)
      let lost = removed(old, adding: bytes)
      #expect(Set(lost).isSubset(of: removedBeforeSparing(sizes, records, adding: bytes)))
      #expect(fits(sizes, without: Set(lost), adding: bytes))
      #expect(removed(old.shuffled(using: &generator), adding: bytes) == lost)
    }
  }

  // Files locked in Finder are known before planning. If nothing else fails,
  // that never costs more copies than the earlier rule, in any folder. They
  // are also copies that rule removed, unless the locked files alone keep the
  // folder too big. Then only the number of files counts, oldest first.
  @Test func knownLocksNeverCostMoreCopies() {
    var generator = Generator()
    for round in 0..<600 {
      // Every tenth folder also has too many files.
      let count = round % 10 == 0 ? 130 : Int.random(in: 5...14, using: &generator)
      let records = (0..<count).map { _ in String(Int.random(in: 0..<(count / 3 + 2), using: &generator)) }
      let sizes = records.map { _ in
        count == 130 && Int.random(in: 0..<20, using: &generator) > 0
          ? 1 : [0, limit / 4, limit / 2, limit].randomElement(using: &generator)!
      }
      let bytes = Int.random(in: 1...limit, using: &generator)
      let locked = Set(sizes.indices.filter { _ in Int.random(in: 0..<3, using: &generator) == 0 })
      let lost = removed(
        copies(sizes, records: records), record: "0", adding: bytes, locked: locked, known: locked)
      let before = removedBeforeSparing(sizes, records, record: "0", adding: bytes, locked: locked)
      #expect(locked.isDisjoint(with: lost))
      #expect(lost.count <= before.count)
      if locked.reduce(bytes, { $0 + sizes[$1] }) <= RecoveredSettings.folderBytes {
        #expect(Set(lost).isSubset(of: before))
      }
      #expect(fits(sizes, without: Set(lost), adding: bytes) || !fits(sizes, without: before, adding: bytes))
    }
  }

  @Test func knowingALockEarlySavesACopy() {
    // Found only by trying, these two locked files cost a fourth copy.
    let sizes = [1, 32, 64, 64, 0, 32, 4, 16, 64, 5, 0, 0, 1, 1, 64, 0].map { $0 << 20 }
    let records = [0, 5, 1, 0, 4, 1, 4, 0, 2, 3, 4, 4, 4, 5, 0, 6].map(String.init)
    let lost = removed(
      copies(sizes, records: records), record: "0", adding: 51 << 20, locked: [0, 11], known: [0, 11])
    #expect(Set(lost) == [3, 7, 14])
  }

  #if canImport(Darwin)
    @Test func aFileLockedInFinderIsNeverTried() throws {
      let files = FileManager.default
      let folder = files.temporaryDirectory.appending(component: UUID().uuidString)
      try files.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? files.removeItem(at: folder) }
      func copy(_ index: Int) throws -> RecoveredSettings.Copy {
        let url = folder.appending(component: String(index))
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return RecoveredSettings.Copy(url: url, info: info, record: "a")
      }
      // Locking updates the change time. Lock the first file before making
      // the others so that it stays the oldest.
      let first = folder.appending(component: "0")
      try Data([0]).write(to: first)
      try #require(chflags(first.path, UInt32(UF_IMMUTABLE)) == 0)
      defer { _ = chflags(first.path, 0) }
      for index in 1..<5 { try Data([0]).write(to: folder.appending(component: String(index))) }
      let old = try (0..<5).map(copy)
      #expect(old.map(\.isLocked) == [true, false, false, false, false])
      // With the new copy the setting has six, so two have to go.
      var tried: [String] = []
      RecoveredSettings.prune(old, record: "a", adding: 1) {
        tried.append($0.url.lastPathComponent)
        return true
      }
      #expect(tried == ["1", "2"])
      try #require(chflags(first.path, 0) == 0)
      #expect(try !copy(0).isLocked)
    }
  #endif

  // A file can also resist deletion for reasons that only show on trying,
  // such as changed permissions. Then none of the above is certain. The
  // earlier rule met the file early and chose differently, while the plan may
  // have spared it or found out late. That can rarely cost a copy more. None
  // of these folders do, and a limit the earlier rule met is still met.
  @Test func copiesThatFailToGoStillLeaveRoomWithoutCostingMoreHere() {
    var generator = Generator()
    for _ in 0..<400 {
      let records = (0..<Int.random(in: 5...14, using: &generator)).map { _ in
        String(Int.random(in: 0..<6, using: &generator))
      }
      let sizes = records.map { _ in [0, limit / 4, limit / 2, limit].randomElement(using: &generator)! }
      let bytes = Int.random(in: 1...limit, using: &generator)
      let locked = Set(sizes.indices.filter { _ in Int.random(in: 0..<4, using: &generator) == 0 })
      let attempts = removed(copies(sizes, records: records), adding: bytes, locked: locked)
      #expect(attempts.count == Set(attempts).count)
      let lost = Set(attempts).subtracting(locked)
      let before = removedBeforeSparing(sizes, records, adding: bytes, locked: locked)
      #expect(lost.count <= before.count)
      #expect(fits(sizes, without: lost, adding: bytes) || !fits(sizes, without: before, adding: bytes))
    }
  }

  @Test func nothingGoesForSpaceThatCannotBeFreed() {
    // The four large files alone are over the limit and cannot be removed.
    let large = Array(repeating: limit, count: 4)
    let pairs = copies(
      Array(repeating: 4096, count: 40) + large, records: (0..<44).map { String($0 < 40 ? $0 / 2 : $0) })
    #expect(removed(pairs, locked: [40, 41, 42, 43]) == [40, 41, 42, 43])

    // With the new copy there are 131 files, so three still have to go.
    let many = copies(Array(repeating: 4096, count: 126) + large)
    let locked: Set = [126, 127, 128, 129]
    #expect(Set(removed(many, locked: locked)).subtracting(locked) == [0, 1, 2])
  }

  @Test func aCopyThatIsGoneCountsWhenPlanningAgain() {
    // The first deletion works and the next one fails. Forgetting the space
    // that the first one freed would cost a third copy.
    let sizes = [4, 57, 49, 16, 48, 64, 64, 0, 64].map { $0 << 20 }
    let records = ["a", "a", "b", "b", "a", "b", "b", "b", "a"]
    let locked: Set = [0, 1, 4]
    let attempts = removed(copies(sizes, records: records), record: "a", adding: 2 << 20, locked: locked)
    let before = removedBeforeSparing(sizes, records, record: "a", adding: 2 << 20, locked: locked)
    #expect(Set(attempts).subtracting(locked).count == before.count)
  }
}
