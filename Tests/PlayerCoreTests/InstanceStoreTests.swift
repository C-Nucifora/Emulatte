#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
@testable import AppLaunchers
import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@Suite("The folders that hold instances")
struct InstanceStoreTests {
  private func withStore(_ body: (InstanceStore) throws -> Void) throws {
    let support = FileManager.default.temporaryDirectory.appending(
      path: "instances-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: support) }
    try body(InstanceStore(support: support))
  }

  private func mode(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
  }

  @Test(arguments: [true, false])
  func savingMovesOversizedRecordsWithoutCopying(blocked: Bool) throws {
    try withStore { store in
      let id = try store.create(release: nil).id
      let file = store.directory(id).appending(path: InstanceRecord.fileName)
      let handle = try FileHandle(forWritingTo: file)
      try handle.truncate(atOffset: UInt64(RecoveredSettings.valueBytes + 1))
      try handle.close()
      let folder = PlayerData.Support.recovered.inFolder(store.support)
      var original = stat()
      try #require(lstat(file.path, &original) == 0)
      _ = store.entries()
      #expect(!FileManager.default.fileExists(atPath: folder.path))
      if blocked {
        try Data([1]).write(to: folder)
        #expect(throws: (any Error).self) { try store.save(true, as: "camera", of: id) }
        var current = stat()
        try #require(lstat(file.path, &current) == 0)
        #expect(current.st_ino == original.st_ino && current.st_size == original.st_size)
        return
      }
      try store.save(true, as: "camera", of: id)
      #expect(store.setting("camera", of: id, fallback: false))
      let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      let backup = try #require(copies.first)
      #expect(RecoveredSettings.owns(backup.lastPathComponent))
      var saved = stat()
      try #require(lstat(backup.path, &saved) == 0)
      #expect(saved.st_ino == original.st_ino && saved.st_dev == original.st_dev)
      #expect(saved.st_size == original.st_size)
    }
  }

  @Test func aFailedSetupLeavesNoEmptyInstanceOnRetry() throws {
    try withStore { store in
      let release = TestRelease.make(1)
      let failures: [any Error] = [
        POSIXError(.ENOSPC), POSIXError(.EDQUOT), CocoaError(.fileWriteOutOfSpace),
        CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)]),
        POSIXError(.EIO),
      ]
      for failure in failures {
        do {
          _ = try store.createForSetup(release: release) { _, _ in throw failure }
          Issue.record("The instance was created despite a failed write.")
        } catch let error as PlayerError {
          if (failure as? POSIXError)?.code == .EIO {
            #expect(error.message.contains("permissions"))
          } else {
            #expect(error.message.contains("Free up space on your Mac"))
          }
        }
        #expect(store.entries().isEmpty)
      }
      let reopened = InstanceStore(support: store.support)
      #expect(!reopened.hasInstance(otherThan: nil))
      let retry = try reopened.createForSetup(release: release)
      #expect(retry.record.name == "Android")
      #expect(reopened.entries().compactMap(\.instance) == [retry.record.id])
      #expect(try InstanceRecord.read(in: reopened.directory(retry.record.id)) == retry.record)
    }
  }

  @Test(arguments: [true, false])
  func aFailedFirstSaveKeepsAReplacementOrNonemptyFolder(replaced: Bool) throws {
    try withStore { store in
      let files = FileManager.default
      #expect(throws: PlayerError.self) {
        try store.createForSetup(release: nil) { data, file in
          let folder = file.deletingLastPathComponent()
          if replaced {
            try files.moveItem(at: folder, to: store.support.appending(path: "Original"))
            try PlayerPaths.privateDirectory(folder)
          } else {
            try InstanceRecord.writeData(data, to: file)
          }
          throw POSIXError(.ENOSPC)
        }
      }
      let entry = try #require(store.entries().first)
      #expect((entry.record == nil) == replaced)
    }
  }

  @Test func firstSetupAndCleanupStayWithTheNewFolder() throws {
    try withStore { store in
      let files = FileManager.default
      let setup = try store.createForSetup(release: TestRelease.make(1))
      let path = store.directory(setup.record.id)
      let saved = store.support.appending(path: "New download")
      try InstanceLock(folder: path, checking: setup.folder).unlock()
      try files.moveItem(at: path, to: saved)
      try files.copyItem(at: saved, to: path)
      #expect(throws: PlayerError.self) { try InstanceLock(folder: path, checking: setup.folder) }
      store.discardUnstarted(setup.record, checking: setup.folder)
      #expect(try InstanceRecord.read(in: path) == setup.record)
      try files.moveItem(at: path, to: store.support.appending(path: "Restored copy"))
      try files.moveItem(at: saved, to: path)
      store.discardUnstarted(setup.record, checking: setup.folder)
      #expect(!files.fileExists(atPath: path.path))
    }
  }

  @Test func aNewInstanceIsAPrivateFolderWithARecord() throws {
    try withStore { store in
      #expect(store.entries().isEmpty && !store.hasInstance(otherThan: nil))
      let first = try store.create(release: TestRelease.make(1))
      let folder = store.directory(first.id)
      #expect(try mode(folder) == 0o700)
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Instance.json"])
      #expect(first.name == "Android" && first.release == TestRelease.make(1))
      let opened = try store.record(of: first.id)
      #expect(opened.record == first && opened.saved)

      let second = try store.create(release: nil)
      #expect(second.name == "Android 2" && second.id != first.id)
      let listed = Set(store.entries().compactMap(\.instance))
      #expect(listed == [first.id, second.id])
      #expect(store.hasInstance(otherThan: first.id))
      #expect(InstanceSelection(id: first.id).id == first.id)
    }
  }

  @Test func renamingChangesOnlyTheNameOfTheLockedInstance() throws {
    try withStore { store in
      var record = try store.create(release: TestRelease.make(1))
      let entry = try #require(store.entries().first)
      let other = try store.create(release: nil)
      let lock = try InstanceLock(folder: entry.folder)
      #expect(throws: PlayerError.self) { try store.rename(entry, to: "Games") }
      lock.unlock()
      for name in ["", "   ", "\t\n", " Android ", "A n d r o i d"] {
        #expect(throws: PlayerError.self) { try store.rename(entry, to: name) }
      }
      #expect(try InstanceRecord.read(in: entry.folder) == record)
      try store.save(true, as: "camera", of: record.id)
      try store.rename(entry, to: "  " + other.name + "  ")
      try record.set(true, for: "camera")
      record.name = other.name
      #expect(try InstanceRecord.read(in: entry.folder) == record)
      #expect(throws: PlayerError.self) { try store.rename(entry, to: "Stale") }
      let entries = store.entries()
      #expect(Set(entries.map { $0.identifier(in: entries) }).count == 2)
      let changed = try #require(entries.first { $0.instance == record.id })
      _ = try store.setAside(entry.folder)
      try PlayerPaths.privateDirectory(entry.folder)
      try record.write(in: entry.folder)
      #expect(throws: PlayerError.self) { try store.rename(changed, to: "Replacement") }
    }
  }

  @Test func unreadableNamesNeverReachThePickerOrAlerts() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      let entry = try #require(store.entries().first)
      for proposal in [
        "\u{00}\t\u{07}", "\u{200B}\u{200D}\u{FEFF}", "\u{202E}", "\u{FE0F}\u{034F}",
        " \r\n \u{2028}", String(repeating: "a", count: 100_000),
      ] {
        #expect(throws: PlayerError.self) { try store.rename(entry, to: proposal) }
      }
      #expect(try InstanceRecord.read(in: entry.folder) == record)
      try store.rename(entry, to: "  R\u{202E}e\u{07}ad\r\nand\u{2029}wr\u{200B}ite  ")
      let renamed = try #require(store.entries().first)
      #expect(renamed.name == "Read and write")
      #expect(renamed.record?.name == renamed.name)
      #expect(renamed.record?.displayName == "\u{2068}Read and write\u{2069} · \(record.id.uuidString.prefix(8))")
    }
  }

  @Test func writingSystemsAndEmojiSurviveRenameAndReload() throws {
    try withStore { store in
      _ = try store.create(release: nil)
      let england = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"
      let examples = [
        "👨‍👩‍👧", "🏳️‍🌈", england, "می\u{200C}خواهم", "ශ්\u{200D}රී",
        "العربية", "עברית", "हिन्दी", "ภาษาไทย", "📚", "Cafe\u{301}",
      ]
      for name in examples {
        let entry = try #require(store.entries().first)
        try store.rename(entry, to: name)
        let saved = try #require(store.entries().first)
        let record = try #require(saved.record)
        #expect(record.name.unicodeScalars.elementsEqual(name.unicodeScalars))
        #expect(saved.name.unicodeScalars.elementsEqual(name.unicodeScalars))
        #expect(saved.editableName.unicodeScalars.elementsEqual(name.unicodeScalars))
      }
      let entry = try #require(store.entries().first)
      for invisible in ["\u{200C}", "\u{200D}", "\u{E0020}\u{E007F}", " \u{200C}\u{E0067}\u{200D} "] {
        #expect(throws: PlayerError.self) { try store.rename(entry, to: invisible) }
      }
    }
  }

  @Test func combiningMarksAreBoundedPerCharacterInNewAndExistingNames() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      let folder = store.directory(record.id)
      let accent = "\u{301}"
      let oversized = "a" + String(repeating: accent, count: 100_000) + "b" + accent
      let expected = "a" + String(repeating: accent, count: 16) + "b" + accent
      let entry = try #require(store.entries().first)
      try store.rename(entry, to: oversized)
      let saved = try #require(try InstanceRecord.read(in: folder))
      #expect(saved.name == expected)
      try InstanceRecord.update(in: folder) { $0.name = oversized }
      let legacy = try #require(store.entries().first)
      #expect(legacy.name == expected)
      #expect(legacy.editableName == expected)
      #expect(legacy.record?.displayName == saved.displayName)
    }
  }

  @Test func theByteLimitNeverSplitsACharacterOrRewritesAnOldRecord() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      let folder = store.directory(record.id)
      let entry = try #require(store.entries().first)
      let full = "🏴" + String(repeating: "\u{E0067}", count: 255)
      #expect(full.utf8.count == 1024 && full.count == 1)
      let family = String(repeating: "👨‍👩‍👧", count: 90)
      #expect(family.count == 90 && family.utf8.count > 1024)
      for name in [family, full + "x"] {
        let error = #expect(throws: PlayerError.self) { try store.rename(entry, to: name) }
        #expect(error?.message.contains("1,024 bytes") == true)
        #expect(try InstanceRecord.read(in: folder) == record)
      }
      try store.rename(entry, to: full)
      let saved = try #require(store.entries().first)
      #expect(saved.record?.name == full && saved.name == full)
      let huge = "a" + String(repeating: "\u{200D}", count: 100_000)
      #expect(throws: PlayerError.self) { try store.rename(saved, to: huge) }
      let old = "Books" + huge
      try InstanceRecord.update(in: folder) { $0.name = old }
      let legacy = try #require(store.entries().first)
      #expect(legacy.editableName == "Books" && legacy.name == "Books")
      #expect(legacy.record?.displayName == "\u{2068}Books\u{2069} · \(record.id.uuidString.prefix(8))")
      #expect(try InstanceRecord.read(in: folder)?.name == old)
      // Even the ellipsis must fit when the first 39 characters nearly fill the byte limit.
      let long = "漢" + String(repeating: "\u{200D}", count: 327) + String(repeating: "b", count: 40)
      #expect(long.count == 41 && long.utf8.count == 1024)
      #expect(InstanceText.shortName(long).utf8.count <= 1024)
    }
  }

  @Test func theNameLimitCountsCharactersAndLabelsLeaveRoomForTheID() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      let entry = try #require(store.entries().first)
      let full = String(repeating: "e\u{301}🇦🇺", count: 50)
      #expect(full.count == 100)
      #expect(throws: PlayerError.self) { try store.rename(entry, to: full + "x") }
      try store.rename(entry, to: full)
      let changed = try #require(store.entries().first)
      #expect(changed.editableName == full && changed.record?.name == full)
      #expect(changed.name == String(full.prefix(39)) + "…")
      #expect(changed.record?.displayName == "\u{2068}\(changed.name)\u{2069} · \(record.id.uuidString.prefix(8))")
      try store.rename(changed, to: "Short")
      try InstanceRecord.update(in: entry.folder) { $0.name = "\u{202E}\n\u{200B}" }
      #expect(InstanceText.name(of: entry.folder) == "\u{2068}Android\u{2069} · \(record.id.uuidString.prefix(8))")
      try InstanceRecord.update(in: entry.folder) { $0.name = String(repeating: "x", count: 100_000) }
      let legacy = try #require(store.entries().first)
      #expect(legacy.name.count == 40)
      #expect(legacy.editableName.count == 100)
    }
  }

  @Test func onlyTheNameInTheLabelControlsItsDirection() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      for name in ["مكتبة", "עבודה", "Books 123"] {
        let entry = try #require(store.entries().first)
        // Ignore direction controls supplied by the person or an older record.
        try store.rename(entry, to: "\u{202E}\u{2069}\(name)\u{2068}")
        let saved = try #require(store.entries().first)
        #expect(saved.record?.name == name && saved.editableName == name)
        let isolated = "\u{2068}\(name)\u{2069}"
        #expect(saved.isolatedName == isolated)
        let label = "\(isolated) · \(record.id.uuidString.prefix(8))"
        #expect(saved.record?.displayName == label)
        #expect(InstanceText.name(of: saved.folder) == label)
      }
    }
  }

  @Test func identicalShortIDsExpandInThePicker() throws {
    try withStore { store in
      for suffix in ["1", "2"] {
        let id = try #require(UUID(uuidString: "12345678-0000-0000-0000-00000000000" + suffix))
        try PlayerPaths.privateDirectory(store.directory(id))
        try InstanceRecord(id: id, name: "Work").write(in: store.directory(id))
      }
      let entries = store.entries()
      #expect(entries.count == 2)
      for entry in entries {
        #expect(entry.identifier(in: entries) == entry.instance?.uuidString)
      }
    }
  }

  @Test func launcherNamesFollowTheRecordAfterAnAtomicSave() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      let folder = store.directory(record.id)
      let file = folder.appending(path: InstanceRecord.fileName)
      let old = try FileHandle(forReadingFrom: file)
      defer { try? old.close() }
      try store.save(true, as: "camera", of: record.id)
      var unlinked = stat()
      try #require(fstat(old.fileDescriptor, &unlinked) == 0 && unlinked.st_nlink == 0)

      // A lookup started before the save can return this inode after the rename.
      let state = InstanceRecord.FileState.checked(unlinked, at: file.path)
      #expect(state == .inspect(folder))
      let saved = try store.record(of: record.id).record
      #expect(try InstanceRecord.contents(in: folder, state: state) == .record(saved))

      let link = store.support.appending(path: "another name")
      try FileManager.default.linkItem(at: file, to: link)
      #expect(InstanceRecord.FileState.checked(unlinked, at: file.path) == .unsafe)
      try FileManager.default.removeItem(at: file)
      #expect(InstanceRecord.FileState.checked(unlinked, at: file.path) == .unsafe)
    }
  }

  @Test func launcherNamesTellInstancesApart() throws {
    try withStore { store in
      let ids = try ["1", "2", "3"].map {
        try #require(UUID(uuidString: $0 + "2345678-0000-0000-0000-000000000000"))
      }
      for (id, name) in zip(ids, ["Work", "Work", "Home"]) {
        try PlayerPaths.privateDirectory(store.directory(id))
        try InstanceRecord(id: id, name: name).write(in: store.directory(id))
      }
      #expect(ids.map(store.shownName) == ["Work · 12345678", "Work · 22345678", "Home"])
      #expect(ids.allSatisfy(store.exists))
      try FileManager.default.removeItem(at: store.directory(ids[0]))
      #expect(!store.exists(ids[0]))
      #expect(store.shownName(of: ids[1]) == "Work")
    }
  }

  @Test(arguments: ["11111111", "22222222"])
  func aRenameCannotHideWhichAndroidWillStop(otherPrefix: String) throws {
    try withStore { store in
      // A one-letter name leaves room for a full UUID in the 40-character label.
      let running = try #require(UUID(uuidString: "11111111-0000-0000-0000-000000000001"))
      let copy = try #require(UUID(uuidString: "\(otherPrefix)-0000-0000-0000-000000000002"))
      let target = try #require(UUID(uuidString: "33333333-0000-0000-0000-000000000003"))
      for id in [running, copy, target] {
        try PlayerPaths.privateDirectory(store.directory(id))
        try InstanceRecord(id: id, name: id == target ? "Home" : "A").write(in: store.directory(id))
      }
      let entry = try #require(store.entries().first { $0.instance == target })
      let label = store.shownName(of: running)
      try store.rename(entry, to: label)

      let own = store.shownName(of: target)
      let current = store.shownName(of: running)
      #expect(own != current)
      let question = LauncherText.replace(app: "Notes", own: own, running: current)
      #expect(question.title.contains(label))
      #expect(question.detail.contains("33333333"))
    }
  }

  @Test func aMissingInstanceDoesNotBorrowTheDefaultName() throws {
    try withStore { store in
      let home = try store.create(release: nil)
      let other = try store.create(release: nil)
      try FileManager.default.moveItem(
        at: store.directory(other.id), to: store.support.appending(path: "offline"))
      let own = store.shownName(of: other.id)
      let running = store.shownName(of: home.id)
      #expect(running == "Android")
      #expect(own != running)
      let message = LauncherText.cannotReplace(own: own, running: running, problem: "Folder missing.")
      #expect(message.contains(other.id.uuidString.prefix(8)))
    }
  }

  @Test func longNamesKeepWhatTellsThemApart() throws {
    try withStore { store in
      let ids = try ["1", "2"].map {
        try #require(UUID(uuidString: $0 + "2345678-0000-0000-0000-000000000000"))
      }
      // Both differ from the other only after the part that fits.
      let flags = String(repeating: "\u{1F1E6}\u{1F1FA}", count: 34)
      for (id, end) in zip(ids, ["\u{1F1E9}\u{1F1EA}", "\u{1F1EB}\u{1F1F7}"]) {
        try PlayerPaths.privateDirectory(store.directory(id))
        try InstanceRecord(id: id, name: flags + end).write(in: store.directory(id))
      }
      let shown = ids.map { id in
        var app = LauncherApp(owner: .instance(id), package: "notes", activity: ".Main", label: "Notes")
        app.instanceName = store.shownName(of: id)
        return app.shownName
      }
      #expect(Set(shown).count == 2)
      #expect(shown[0].contains("12345678") && shown[1].contains("22345678"))
    }
  }

  @Test func onlyAMissingFolderProvesThatAnInstanceIsGone() throws {
    try withStore { store in
      // A file in place of the folder can't be looked into, which isn't ENOENT.
      try PlayerPaths.privateDirectory(store.support)
      try Data().write(to: store.root)
      #expect(store.exists(UUID()))
    }
  }

  @Test func aLauncherNamesBothInstancesBeforeStoppingOne() {
    let question = LauncherText.replace(app: "Notes", own: "Work", running: "Home")
    #expect(question.title == "Stop “\u{2068}Home\u{2069}” and open \u{2068}Notes\u{2069}?")
    #expect(question.detail.contains("belongs to “\u{2068}Work\u{2069}”"))
    #expect(question.proceed == "Stop and Open")
  }

  @Test func leftoverLaunchersCanBeFound() {
    #expect(LauncherText.leftover.contains("Applications > Emulatte in your home folder"))
    #expect(LauncherText.leftover.contains("tries again when you open or quit it"))
  }

  @Test func aFailedSwitchSaysWhyAndWhatRunsNow() {
    let own = "“\u{2068}Work\u{2069}”", home = "“\u{2068}Home\u{2069}”"
    #expect(
      LauncherText.cannotReplace(own: "Work", running: "Home", problem: "The disk is full.")
        == "Emulatte can’t start \(own). The disk is full. \(home) is still running.")
    #expect(
      LauncherText.cannotReplace(own: "Work", running: nil, problem: "The disk is full.")
        == "Emulatte can’t start \(own). The disk is full. No Android instance is running.")
    #expect(
      LauncherText.stoppedForNothing(own: "Work", stopped: "Home", problem: "The engine failed.")
        == "Emulatte stopped \(home), but couldn’t start \(own). The engine failed. No Android instance is running.")
  }

  @Test func failedPreparationDiscardsOnlyItsOwnUnusedFolder() throws {
    try withStore { store in
      let empty = try store.create(release: nil)
      let folder = store.directory(empty.id)
      let busy = try InstanceLock(folder: folder)
      store.discardUnstarted(empty)
      #expect(try InstanceRecord.read(in: folder) == empty)
      busy.unlock()
      store.discardUnstarted(empty)
      #expect(!FileManager.default.fileExists(atPath: folder.path))

      let changed = try store.create(release: nil)
      try store.save(true, as: "camera", of: changed.id)
      store.discardUnstarted(changed)
      #expect(store.setting("camera", of: changed.id, fallback: false))

      let other = try store.create(release: nil)
      let disks = store.directory(other.id).appending(path: "disks-7")
      try PlayerPaths.privateDirectory(disks)
      try Data("unchanged".utf8).write(to: disks.appending(path: "userdata.img"))
      store.discardUnstarted(other)
      #expect(try store.record(of: other.id).record == other)
      #expect(try Data(contentsOf: disks.appending(path: "userdata.img")) == Data("unchanged".utf8))
    }
  }

  @Test func aFolderWithoutARecordGetsOneOnlyWhenTheCallerSavesIt() throws {
    try withStore { store in
      let id = UUID()
      let folder = store.directory(id)
      try PlayerPaths.privateDirectory(folder)
      // An instance from before this layout looks like this.
      try Data("old".utf8).write(to: folder.appending(path: "disks.manifest"))
      let opened = try store.record(of: id)
      #expect(!opened.saved && opened.record.id == id && opened.record.release == nil)
      #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Instance.json").path))
      let entry = try #require(store.entries().first)
      #expect(entry.instance == id && entry.record == nil && entry.name == "Android")
    }
  }

  @Test func missingAndSharedFoldersAreRefused() throws {
    try withStore { store in
      let missing = #expect(throws: PlayerError.self) { try store.record(of: UUID()) }
      #expect(missing?.damagedInstance != nil && missing?.offersRemoval == false)
      let id = try store.create(release: nil).id
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: store.directory(id).path)
      let shared = #expect(throws: PlayerError.self) { try store.record(of: id) }
      #expect(shared?.message.contains("not private") == true)
    }
  }

  @Test func settingAsideLeavesAReplacementAtTheSamePathUntouched() throws {
    try withStore { store in
      let files = FileManager.default
      let record = try store.create(release: nil)
      let folder = store.directory(record.id)
      let saved = store.support.appending(path: "Original")
      let disk = folder.appending(path: "userdata.img")
      try Data("original".utf8).write(to: disk)
      let opened = try InstanceFolder(folder, allowMissing: true)
      let failure = #expect(throws: PlayerError.self) {
        try store.setAside(folder) {
          try files.moveItem(at: folder, to: saved)
          // The restored copy has the same ID, name and settings.
          try files.copyItem(at: saved, to: folder)
          try Data("restored".utf8).write(to: disk)
          return true
        }
      }
      #expect(failure?.message.contains("Show in Finder") == true)
      // A background move must still check the directory opened before the dialog.
      #expect(throws: PlayerError.self) { try store.setAside(folder, checking: opened) { true } }
      #expect(try files.contentsOfDirectory(atPath: store.root.path) == [record.id.uuidString])
      #expect(try Data(contentsOf: saved.appending(path: "userdata.img")) == Data("original".utf8))
      #expect(try Data(contentsOf: disk) == Data("restored".utf8))
      #expect(try InstanceRecord.read(in: folder) == record)
      #expect(!files.fileExists(atPath: folder.appending(path: InstanceLock.fileName).path))
    }
  }

  @Test func settingAsideAMissingFolderRefusesOneThatAppears() throws {
    try withStore { store in
      let folder = store.directory(UUID())
      let absent = try store.setAside(folder) { true }
      #expect(absent == nil)
      #expect(throws: PlayerError.self) {
        try store.setAside(folder) {
          try PlayerPaths.privateDirectory(folder)
          return true
        }
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
  }

  @Test func settingAsideRefusesALinkBackToTheOriginalFolder() throws {
    try withStore { store in
      let files = FileManager.default
      let folder = store.directory(try store.create(release: nil).id)
      let saved = store.support.appending(path: "Original")
      #expect(throws: PlayerError.self) {
        try store.setAside(folder) {
          try files.moveItem(at: folder, to: saved)
          try files.createSymbolicLink(at: folder, withDestinationURL: saved)
          return true
        }
      }
      #expect(throws: PlayerError.self) { try store.setAside(folder) }
      #expect(try files.contentsOfDirectory(atPath: saved.path) == [InstanceRecord.fileName])
    }
  }

  @Test func settingAsideRenamesAndKeepsEverything() throws {
    try withStore { store in
      let record = try store.create(release: TestRelease.make(4))
      let folder = store.directory(record.id)
      try Data("disk".utf8).write(to: folder.appending(path: "userdata.img"))
      let now = Date(timeIntervalSince1970: 1_800_000_000)
      #expect(throws: CancellationError.self) { try store.setAside(folder) { false } }
      let aside = try #require(try store.setAside(folder, now: now) { true })
      #expect(aside.lastPathComponent.hasPrefix("\(record.id.uuidString) set aside 20"))
      #expect(!FileManager.default.fileExists(atPath: folder.path))
      #expect(try Data(contentsOf: aside.appending(path: "userdata.img")) == Data("disk".utf8))
      // It is listed with its name and release, and nothing starts from it.
      let entry = try #require(store.entries().first)
      #expect(entry.instance == nil && entry.setAside != nil && entry.folder.path == aside.path)
      #expect(entry.record?.release == TestRelease.make(4) && entry.name == "Android")
      #expect(!store.hasInstance(otherThan: nil))
      // Gone already, so there is nothing to rename.
      #expect(try store.setAside(folder, now: now) == nil)
      // A folder that was set aside is not set aside again.
      #expect(throws: PlayerError.self) { try store.setAside(aside) }
    }
  }

  @Test func aManagerWithoutInstanceLocksStillProtectsItsDisks() throws {
    try withStore { store in
      let folder = store.directory(try store.create(release: nil).id)
      do {
        let older = try SessionLock(support: store.support)
        defer { withExtendedLifetime(older) {} }
        let busy = #expect(throws: PlayerError.self) { try store.setAside(folder) }
        #expect(busy?.message == "Another copy of Emulatte is managing this session.")
        let entry = try #require(store.entries().first)
        let trash = #expect(throws: PlayerError.self) {
          try store.remove(entry, state: { InstanceState(kind: .none) })
        }
        #expect(trash?.message == busy?.message)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Instance.lock").path))
      }
      let moving = try SessionLock(support: store.support, shared: true)
      defer { withExtendedLifetime(moving) {} }
      #expect(throws: PlayerError.self) { try SessionLock(support: store.support) }
      #expect(try store.setAside(folder) != nil)
    }
  }

  #if os(Linux)
    @Test(arguments: [false, true])
    func aChildCannotReleaseItsParentsManagerLock(shared: Bool) throws {
      try withStore { store in
        let parent = try SessionLock(support: store.support, shared: shared)
        defer { withExtendedLifetime(parent) {} }
        do {
          let child = try #require(SessionLock(inheriting: parent, ownerPID: getppid()))
          withExtendedLifetime(child) {}
        }
        #expect(throws: PlayerError.self) {
          try SessionLock(support: store.support, shared: !shared)
        }
      }
    }

    @Test(arguments: [false, true])
    func aStartingProcessDoesNotProlongTheManagerLock(shared: Bool) throws {
      try withStore { store in
        let inherited: SessionLock
        do {
          let owner = try SessionLock(support: store.support, shared: shared)
          defer { withExtendedLifetime(owner) {} }
          #expect(throws: PlayerError.self) {
            try SessionLock(support: store.support, shared: !shared)
          }
          inherited = try #require(SessionLock(inheriting: owner, ownerPID: getppid()))
        }
        defer { withExtendedLifetime(inherited) {} }
        let next = try SessionLock(support: store.support, shared: !shared)
        defer { withExtendedLifetime(next) {} }
        #expect(throws: PlayerError.self) { try SessionLock(support: store.support) }
      }
    }
  #endif

  @Test func anInstanceInUseIsNeitherMovedNorRemoved() throws {
    try withStore { store in
      let first = store.directory(try store.create(release: nil).id)
      let second = store.directory(try store.create(release: nil).id)
      // As held while Android runs from it, or while an update changes it.
      var lock: InstanceLock? = try InstanceLock(folder: first)
      let busy = #expect(throws: PlayerError.self) { try store.setAside(first) }
      #expect(busy?.message.contains("in use") == true)
      let entry = try #require(store.entries().first { $0.folder.path == first.path })
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { InstanceState(kind: .none) })
      }
      #expect(throws: PlayerError.self) { try InstanceLock(folder: first) }
      #expect(FileManager.default.fileExists(atPath: first.path))
      // Each instance has its own lock, so the other one is free.
      #expect(try store.setAside(second) != nil)
      withExtendedLifetime(lock) {}
      lock = nil
      #expect(try store.setAside(first) != nil)
      #expect(store.entries().allSatisfy { $0.instance == nil })
    }
  }

  @Test(arguments: [false, true])
  func anEngineThatOutlivesTheAppStillProtectsItsFolder(setAside: Bool) throws {
    try withStore { store in
      let record = try store.create(release: nil)
      if setAside { _ = try store.setAside(store.directory(record.id)) }
      let entry = try #require(store.entries().first)
      let file = entry.folder.appending(path: "vm.lock")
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
      do {
        defer {
          stop.fileHandleForWriting.closeFile()
          engine.waitUntilExit()
        }
        try #require(ready.fileHandleForReading.readData(ofLength: 1) == Data("1".utf8))
        if !setAside {
          let busy = #expect(throws: PlayerError.self) { try store.rename(entry, to: "Work") }
          #expect(busy?.message == InstanceStore.engineBusy.message)
          #expect(try InstanceRecord.read(in: entry.folder) == record)
        }
        let old = try InstanceState.forRemoval(.init(
          status: 81, output: "", errors: "error: instance: old-layout: cannot open"), features: [EngineWord.instanceState])
        for state in [old, InstanceState(kind: .confirmed), InstanceState(kind: .confirmed, held: false)] {
          let error = #expect(throws: PlayerError.self) {
            try store.remove(entry, state: { state }) { _ in
              Issue.record("Moved the engine’s open disks")
              return nil
            }
          }
          #expect(error?.message == InstanceStore.engineBusy.message)
        }
        #expect(throws: PlayerError.self) { try store.setAside(entry.folder) }
        #expect(entry.stillPresent())
      }
      #expect(engine.terminationStatus == 0)
      if !setAside {
        try store.rename(entry, to: "Work")
        #expect(try InstanceRecord.read(in: entry.folder)?.name == "Work")
        #expect(try store.setAside(entry.folder) != nil)
      }
    }
  }

  @Test func aLockThatCannotBeCheckedBlocksBothMoves() throws {
    try withStore { store in
      _ = try store.create(release: nil)
      let entry = try #require(store.entries().first)
      let file = entry.folder.appending(path: "vm.lock")
      let files = FileManager.default
      for directory in [false, true] {
        if directory {
          try files.createDirectory(at: file, withIntermediateDirectories: false)
        } else {
          try files.createSymbolicLink(at: file, withDestinationURL: store.support.appending(path: "gone"))
        }
        #expect(throws: PlayerError.self) {
          try store.remove(entry, state: { InstanceState(kind: .none) }) { _ in
            Issue.record("Ignored an invalid lock")
            return nil
          }
        }
        #expect(throws: PlayerError.self) { try store.setAside(entry.folder) }
        #expect(throws: PlayerError.self) { try store.rename(entry, to: "Work") }
        try files.removeItem(at: file)
      }
    }
  }

  @Test func theAppsLockMustBeAnOrdinaryFileInThisInstance() throws {
    try withStore { store in
      let folder = store.directory(try store.create(release: nil).id)
      let lock = folder.appending(path: InstanceLock.fileName)
      let files = FileManager.default
      let other = store.support.appending(path: "unrelated")
      try Data("untouched".utf8).write(to: other)
      try files.createSymbolicLink(at: lock, withDestinationURL: other)
      #expect(throws: PlayerError.self) { try InstanceLock(folder: folder) }
      try files.removeItem(at: lock)
      try files.linkItem(at: other, to: lock)
      #expect(throws: PlayerError.self) { try InstanceLock(folder: folder) }
      try files.removeItem(at: lock)
      try files.createDirectory(at: lock, withIntermediateDirectories: false)
      #expect(throws: PlayerError.self) { try InstanceLock(folder: folder) }
      #expect(try String(contentsOf: other, encoding: .utf8) == "untouched")
      #expect(!files.fileExists(atPath: folder.appending(path: "vm.lock").path))
    }
  }

  @Test func questionsNameTheFolderEvenIfItsRecordIsUnreadable() throws {
    try withStore { store in
      let id = try store.create(release: nil).id
      let folder = store.directory(id)
      try InstanceRecord.update(in: folder) { $0.name = "Work" }
      #expect(InstanceText.name(of: folder) == "\u{2068}Work\u{2069} · \(id.uuidString.prefix(8))")
      try Data("{".utf8).write(to: folder.appending(path: InstanceRecord.fileName))
      #expect(InstanceText.name(of: folder) == "\u{2068}Android\u{2069} · \(id.uuidString.prefix(8))")
    }
  }

  @Test func settingsOfAnInstanceLiveInItsRecord() throws {
    try withStore { store in
      let id = try store.create(release: nil).id
      #expect(store.setting("localNetwork", of: id, fallback: false) == false)
      try store.save(true, as: "localNetwork", of: id)
      try store.save(["a", "b"], as: "words", of: id)
      #expect(store.setting("localNetwork", of: id, fallback: false))
      #expect(store.setting("words", of: id, fallback: [String]()) == ["a", "b"])
      // An instance without a record keeps nothing and loses nothing.
      let missing = UUID()
      #expect(throws: PlayerError.self) { try store.save(true, as: "localNetwork", of: missing) }
      #expect(store.setting("localNetwork", of: missing, fallback: false) == false)
      #expect(!FileManager.default.fileExists(atPath: store.directory(missing).path))
    }
  }

  @Test func onlyFoldersOfTheStoreCanBeMovedOrRemoved() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      let outside = store.support.appending(path: record.id.uuidString, directoryHint: .isDirectory)
      try PlayerPaths.privateDirectory(outside)
      #expect(throws: PlayerError.self) { try store.setAside(outside) }
      let entry = try #require(store.entries().first)
      let other = InstanceStore(support: outside)
      #expect(throws: PlayerError.self) {
        try other.remove(entry, state: { InstanceState(kind: .none) })
      }
      #expect(FileManager.default.fileExists(atPath: outside.path))
      // Other things in the folder are not instances.
      try Data().write(to: store.root.appending(path: ".DS_Store"))
      try PlayerPaths.privateDirectory(store.root.appending(path: "Notes"))
      #expect(store.entries().map(\.instance) == [record.id])
    }
  }

  @Test func aRestoredPairInASetAsideFolderNeedsTheSameConfirmationAsAPendingUpdate() throws {
    try withStore { store in
      let record = try store.create(release: nil)
      _ = try store.setAside(store.directory(record.id))
      let entry = try #require(store.entries().first)
      let pair = try InstanceState(line: "state=damaged reason=replaced-disks current=3 previous=1")
      let single = try InstanceState(line: "state=damaged reason=replaced-disks current=3")
      try store.checkRemoval(entry, state: pair)
      let changes: [(InstanceState, InstanceState?)] = [(pair, nil), (pair, single), (single, pair)]
      for (current, confirmed) in changes {
        let failure = #expect(throws: PlayerError.self) {
          try store.remove(entry, state: { current }, confirmed: confirmed) { _ in
            Issue.record("Moved a restored pair without matching confirmation")
            return nil
          }
        }
        #expect(failure?.message == InstanceText.changedInstance)
      }
      #expect(entry.stillPresent())
    }
  }

  @Test func removalRechecksTheRecordAndFolderAfterConfirmation() throws {
    try withStore { store in
      let original = try store.create(release: nil)
      let entry = try #require(store.entries().first)
      let idle = InstanceState(kind: .none)
      try store.checkRemoval(entry, state: idle)
      try store.rename(entry, to: "Work")
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { idle }) { _ in
          Issue.record("Moved an instance whose name changed")
          return nil
        }
      }
      _ = try store.setAside(entry.folder)
      try PlayerPaths.privateDirectory(entry.folder)
      try original.write(in: entry.folder)
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { idle }) { _ in
          Issue.record("Moved a replacement folder")
          return nil
        }
      }
    }
  }

  @Test func aFailedUndoReportsClearedSettingsAndDefaultsToOff() throws {
    try withStore { store in
      let id = try store.create(release: nil).id
      var camera = CameraSettings()
      camera.enabled = true
      try camera.save(id, store: store)
      var features = InstanceFeatures()
      features.allowLocalNetwork = true
      try features.save(id, store: store)
      let entry = try #require(store.entries().first)
      let failure = #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { InstanceState(kind: .none) }) { folder in
          let cleared = try #require(try InstanceRecord.read(in: folder))
          #expect(cleared.settings.isEmpty)
          // Keep the folder but make replacing the record impossible even as root.
          let record = folder.appending(path: InstanceRecord.fileName)
          try FileManager.default.moveItem(at: record, to: folder.appending(path: "cleared"))
          try FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
          throw CocoaError(.fileWriteNoPermission)
        }
      }
      #expect(failure?.message.contains("settings were cleared") == true)
      #expect(entry.stillPresent())
      #expect(!CameraSettings.load(id, store: store).enabled)
      #expect(!InstanceFeatures.load(id, store: store).allowLocalNetwork)
    }
  }

  @Test(arguments: ["damaged", "newer", "newer fields", "wrong instance", "missing", "empty"])
  func removeWithoutAReadableRecord(kind: String) throws {
    try withStore { store in
      let selected = try store.create(release: nil)
      let id = UUID(), folder = store.directory(id)
      try PlayerPaths.privateDirectory(folder)
      let file = folder.appending(path: InstanceRecord.fileName)
      let saved = folder.appending(path: InstanceRecord.setAsideName)
      var record = InstanceRecord(id: id, name: "Old")
      try record.set(true, for: "camera")
      switch kind {
      case "damaged": try Data("broken".utf8).write(to: file)
      case "newer":
        record.format += 1
        try record.write(in: folder)
      case "newer fields": try Data(#"{"format":2,"renamed":true}"#.utf8).write(to: file)
      case "wrong instance": try selected.write(in: folder)
      case "missing": try Data([1]).write(to: folder.appending(path: "userdata.img"))
      default: break
      }
      let bytes = try? Data(contentsOf: file)
      let entry = try #require(store.entries().first { $0.instance == id })
      #expect(entry.record == nil)
      let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
      #expect(entry.folderCreated == attributes[.creationDate] as? Date)
      #if canImport(Darwin)
        #expect(entry.folderCreated != nil)
      #endif
      let text = InstanceText.removal(state: .init(kind: .confirmed), usage: nil, entry: entry)
      if kind.hasPrefix("newer") {
        #expect(entry.detail == "Needs a newer Emulatte")
        #expect(text.contains("Update Emulatte to use it.") && !text.contains("damaged"))
        let failure = #expect(throws: PlayerError.self) { try store.record(of: id) }
        #expect(failure?.message == InstanceText.newerRecord)
      } else {
        #expect(entry.detail == "Details unavailable")
        #expect(!text.contains("Update Emulatte"))
      }
      if bytes != nil { #expect(text.contains("settings file, Instance.json")) }
      let state = InstanceState(kind: kind == "empty" ? .none : .oldLayout)
      try store.checkRemoval(entry, state: state)
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let key = InstancePreferences.clipboard
      defaults.set([id.uuidString, selected.id.uuidString], forKey: key)
      let permission = "accessibilitySharing.\(id).\(UUID())"
      defaults.set(UUID().uuidString, forKey: permission)
      let trash = store.support.appending(path: "Trash")
      try store.remove(entry, state: {
        #expect(throws: PlayerError.self) { try SessionLock(support: store.support) }
        #expect(throws: PlayerError.self) { try InstanceLock(folder: folder) }
        return state
      }, defaults: defaults) { target in
        #expect(target == folder)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect((try? Data(contentsOf: saved)) == bytes)
        #expect(defaults.stringArray(forKey: key) == [selected.id.uuidString])
        #expect(defaults.string(forKey: permission) == nil)
        try FileManager.default.moveItem(at: target, to: trash)
        return trash
      }
      #expect(try store.record(of: selected.id).record == selected)
      try FileManager.default.moveItem(at: trash, to: folder)
      if bytes != nil {
        #expect(throws: PlayerError.self) { try store.record(of: id) }
        #expect(try Data(contentsOf: saved) == bytes)
      }
      #expect(store.entries().first { $0.instance == id }?.record == nil)
    }
  }

  @Test func evenAReadableSetAsideRecordIsNeverUsed() throws {
    try withStore { store in
      let id = try store.create(release: nil).id
      try store.save(true, as: "localNetwork", of: id)
      let folder = store.directory(id)
      try FileManager.default.moveItem(
        at: folder.appending(path: InstanceRecord.fileName),
        to: folder.appending(path: InstanceRecord.setAsideName))
      let entry = try #require(store.entries().first)
      #expect(entry.record == nil && entry.instance == id)
      #expect(entry.detail == "Settings set aside")
      #expect(entry.recoveryAdvice == InstanceText.recordSetAside)
      #expect(!store.setting("localNetwork", of: id, fallback: false))
      #expect(throws: PlayerError.self) { try store.record(of: id) }
      #expect(!FileManager.default.fileExists(atPath: folder.appending(path: InstanceRecord.fileName).path))
      let saved = folder.appending(path: InstanceRecord.setAsideName)
      let bytes = try Data(contentsOf: saved)
      var before = stat()
      try #require(lstat(saved.path, &before) == 0)
      let destination = store.support.appending(path: "Trash")
      try store.remove(entry, state: { InstanceState(kind: .oldLayout) }) { target in
        try FileManager.default.moveItem(at: target, to: destination)
        return destination
      }
      let kept = destination.appending(path: InstanceRecord.setAsideName)
      var after = stat()
      try #require(lstat(kept.path, &after) == 0)
      #expect(before.st_ino == after.st_ino && before.st_dev == after.st_dev)
      #expect(try Data(contentsOf: kept) == bytes)
      #expect(try Set(FileManager.default.contentsOfDirectory(atPath: destination.path)) == [
        InstanceRecord.setAsideName, InstanceLock.fileName,
      ])
    }
  }

  @Test(arguments: [true, false])
  func linkedSettingsCannotBeOpenedOrRemoved(symbolic: Bool) throws {
    try withStore { store in
      let record = try store.create(release: nil)
      let folder = store.directory(record.id)
      let file = folder.appending(path: InstanceRecord.fileName)
      let outside = store.support.appending(path: "original")
      let manager = FileManager.default
      try manager.moveItem(at: file, to: outside)
      if symbolic {
        try manager.createSymbolicLink(at: file, withDestinationURL: outside)
      } else {
        try manager.linkItem(at: outside, to: file)
      }
      let entry = try #require(store.entries().first)
      #expect(entry.record == nil)
      let failure = #expect(throws: PlayerError.self) { try store.record(of: record.id) }
      #expect(failure?.message == InstanceText.unsafeRecord)
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { InstanceState(kind: .confirmed) }) { _ in
          Issue.record("Moved a linked settings file")
          return nil
        }
      }
      #expect(try Data(contentsOf: outside) == Data(contentsOf: file))
    }
  }

  @Test func unreadableRecordChangesAndConflictsStopRemoval() throws {
    try withStore { store in
      let id = try store.create(release: nil).id
      let folder = store.directory(id)
      let file = folder.appending(path: InstanceRecord.fileName)
      let saved = folder.appending(path: InstanceRecord.setAsideName)
      try Data("first".utf8).write(to: file)
      let stale = try #require(store.entries().first)
      try Data("second".utf8).write(to: file, options: .atomic)
      let state = InstanceState(kind: .oldLayout)
      #expect(throws: PlayerError.self) {
        try store.remove(stale, state: { state }) { _ in Issue.record("Moved a replacement"); return nil }
      }
      let entry = try #require(store.entries().first)
      try Data("existing".utf8).write(to: saved)
      let error = #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { state }) { _ in Issue.record("Overwrote a file"); return nil }
      }
      #expect(error?.message == InstanceText.recordConflict)
      #expect(try String(contentsOf: saved, encoding: .utf8) == "existing")
      #expect(try String(contentsOf: file, encoding: .utf8) == "second")
    }
  }

  @Test(arguments: [true, false])
  func failedRemovalRestoresTheRecordWithoutOverwritingANewFile(conflict: Bool) throws {
    try withStore { store in
      let id = try store.create(release: nil).id
      let folder = store.directory(id)
      let file = folder.appending(path: InstanceRecord.fileName)
      let saved = folder.appending(path: InstanceRecord.setAsideName)
      try Data("original".utf8).write(to: file)
      let entry = try #require(store.entries().first)
      let error = #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { InstanceState(kind: .oldLayout) }) { _ in
          #expect(try String(contentsOf: saved, encoding: .utf8) == "original")
          if conflict { try Data("replacement".utf8).write(to: file) }
          throw CocoaError(.fileWriteNoPermission)
        }
      }
      #expect(entry.stillPresent())
      #expect(try String(contentsOf: file, encoding: .utf8) == (conflict ? "replacement" : "original"))
      if conflict {
        #expect(error?.message == InstanceText.cannotRestoreRecord)
        #expect(try String(contentsOf: saved, encoding: .utf8) == "original")
      } else {
        #expect(!FileManager.default.fileExists(atPath: saved.path))
      }
    }
  }

  @Test(arguments: ["denied", "revoked", UUID().uuidString], [true, false])
  func failedRemovalRestoresTheAccessibilityChoice(choice: String, unreadable: Bool) throws {
    try withStore { store in
      let record = try store.create(release: nil)
      if unreadable {
        let file = store.directory(record.id).appending(path: InstanceRecord.fileName)
        try Data("damaged".utf8).write(to: file)
      }
      let entry = try #require(store.entries().first)
      #expect(entry.needsRecordSetAside == unreadable)
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let guest = UUID()
      let key = "accessibilitySharing.\(record.id).\(guest)"
      let attached = "accessibilitySharing.attached.\(guest)"
      defaults.set(choice, forKey: key)
      defaults.set("denied", forKey: attached)
      let idle = InstanceState(kind: unreadable ? .oldLayout : .none)
      var reachedMove = false
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { idle }, defaults: defaults) { _ in
          reachedMove = true
          #expect(defaults.object(forKey: key) == nil && defaults.object(forKey: attached) == nil)
          throw CocoaError(.fileWriteNoPermission)
        }
      }
      #expect(reachedMove && defaults.string(forKey: key) == choice)
      #expect(defaults.string(forKey: attached) == "denied")
      // Setting aside and restoring an unreadable record changes its ctime.
      // Each new confirmation must identify the current file.
      let second = try #require(store.entries().first)
      #expect(throws: PlayerError.self) {
        try store.remove(second, state: { idle }, defaults: defaults) { _ in
          defaults.set("revoked", forKey: key)
          throw CocoaError(.fileWriteNoPermission)
        }
      }
      #expect(defaults.string(forKey: key) == "revoked")
      let third = try #require(store.entries().first)
      #expect(throws: PlayerError.self) {
        try store.remove(third, state: { idle }, defaults: defaults) { folder in
          try FileManager.default.moveItem(at: folder, to: store.support.appending(path: "Moved"))
          try PlayerPaths.privateDirectory(folder)
          throw CocoaError(.fileWriteNoPermission)
        }
      }
      #expect(defaults.object(forKey: key) == nil && defaults.object(forKey: attached) == nil)
    }
  }

  @Test(arguments: [false, true])
  func onlyAnIdleInstanceCanGoToTheTrash(recovered: Bool) throws {
    try withStore { store in
      let record = try store.create(release: nil)
      try store.save(true, as: "camera", of: record.id)
      let entry = try #require(store.entries().first)
      for line in ["state=none held=yes", "state=old-layout held=yes",
                   InstanceStateTests.pending(attempts: 0), "state=future"] {
        let state = try InstanceState(line: line)
        #expect(throws: PlayerError.self) {
          try store.remove(entry, state: { state }) { _ in
            Issue.record("Moved a busy or unknown instance")
            return nil
          }
        }
      }
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let keys = [InstancePreferences.clipboard, InstancePreferences.notifications]
      defaults.set(recovered, forKey: "hostStateRequiresOptIn")
      for key in keys { defaults.set([record.id.uuidString], forKey: key) }
      let failure = #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { try InstanceState(line: "state=none held=no") }, defaults: defaults) { _ in
          // Simulate an exit immediately after the folder moves. Nothing
          // after this callback should be needed to turn off sharing.
          let saved = try #require(testDefaults(suiteName: suite))
          for key in keys { #expect(saved.stringArray(forKey: key) == []) }
          throw CocoaError(.fileWriteNoPermission)
        }
      }
      #expect(failure?.message.contains("sharing are off") == true)
      let match = recovered ? "Match this Mac is off." : "Match this Mac uses its defaults."
      #expect(failure?.message.contains(match) == true)
      #expect(failure?.message.contains("full volume and unmuted") == true)
      for key in keys { #expect(defaults.stringArray(forKey: key) == []) }
      #expect(try InstanceRecord.read(in: entry.folder) == entry.record)
      let destination = store.support.appending(path: "Trash").appending(path: record.id.uuidString)
      try PlayerPaths.privateDirectory(destination.deletingLastPathComponent())
      try store.remove(entry, state: {
        #expect(throws: PlayerError.self) { try InstanceLock(folder: entry.folder) }
        return try InstanceState(line: "state=none")
      }) { folder in
        try FileManager.default.moveItem(at: folder, to: destination)
        return destination
      }
      #expect(try InstanceRecord.read(in: destination) == record)
      #expect(store.entries().isEmpty)
    }
  }

  #if canImport(Darwin)
    @Test func removingMovesTheFolderToTheTrash() throws {
      try withStore { store in
        let record = try store.create(release: nil)
        let folder = store.directory(record.id)
        let entry = try #require(store.entries().first)
        guard let place = try store.remove(entry, state: { InstanceState(kind: .none) }) else { return }
        defer { try? FileManager.default.removeItem(at: place) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: place.appending(path: "Instance.json").path))
        #expect(store.entries().isEmpty)
      }
    }
  #endif

  @Test func sizesCountWhatADiskReallyTakes() throws {
    try withStore { store in
      let folder = store.directory(try store.create(release: nil).id)
      let disks = folder.appending(path: "disks-1", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: disks, withIntermediateDirectories: false)
      // A sparse disk: 64 MiB long with one megabyte written.
      let disk = disks.appending(path: "userdata.img")
      try Data(repeating: 7, count: 1 << 20).write(to: disk)
      let handle = try FileHandle(forWritingTo: disk)
      try handle.truncate(atOffset: 64 << 20)
      try handle.synchronize()
      try handle.close()
      // Compression and delayed allocation can use less than the bytes written.
      var info = stat()
      try #require(lstat(disk.path, &info) == 0)
      let allocated = Int64(info.st_blocks) * 512
      #expect(InstanceStore.allocatedBytes(disk) == allocated)
      let size = InstanceStore.allocatedBytes(folder)
      #expect(size >= allocated && size < 8 << 20)
      let contents = InstanceStore.contents(of: folder)
      // A compressed disk can occupy as few blocks as the settings file.
      #expect(contents.map(\.name).sorted() == ["Instance.json", "disks-1"])
      let largest = try #require(contents.first)
      let smallest = try #require(contents.last)
      #expect(largest.bytes >= smallest.bytes)
      if largest.bytes == smallest.bytes { #expect(largest.name < smallest.name) }
      let summary = InstanceStore.summary(of: folder)
      #expect(summary.contains("disks-1 (") && summary.contains("Instance.json ("))
      #expect(InstanceStore.summary(of: folder, limit: 1).contains("1 more"))
      #expect(InstanceStore.summary(of: disks.appending(path: "none")) == "The folder is empty.")
      #expect(InstanceStore.allocatedBytes(folder.appending(path: "missing")) == 0)
    }
  }

  @Test func freeSpaceIsKnownBeforeTheFirstInstance() throws {
    try withStore { store in
      let free = try #require(store.availableSpaceBytes)
      #expect(free >= 0)
      #expect(!FileManager.default.fileExists(atPath: store.support.path))
    }
  }

  #if os(macOS)
    @Test func reselectingTheSameImageFolderKeepsTheDataDisk() throws {
      try withStore { store in
        let selected = InstanceSelection(id: try store.create(release: nil).id)
        let images = store.support.appending(path: "Images", directoryHint: .isDirectory)
        let alias = store.support.appending(path: "Alias")
        try PlayerPaths.privateDirectory(images)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: images)
        var settings = RuntimeConfiguration()
        settings.images = images
        settings.selection = selected
        settings.images = images
        #expect(settings.selection == selected)
        settings.images = alias
        #expect(settings.selection == selected)
        settings.images = store.support.appending(path: "Other")
        #expect(settings.selection == nil)

        settings.executable = URL(filePath: "/engine/avo-vmm")
        settings.images = nil
        settings.selection = selected
        #expect(settings.isConfigured(with: nil))
        let restored = try JSONDecoder().decode(
          RuntimeConfiguration.self, from: JSONEncoder().encode(settings))
        #expect(restored.selection == selected && restored.images == nil)
      }
    }

    @Test func settingsNameAnInstanceAndChoosingImagesAsksForANewOne() throws {
      var settings = RuntimeConfiguration()
      #expect(settings.mode == .managed && settings.images == nil && settings.selection == nil)
      #expect(settings.storageGB == 64 && !settings.isConfigured)
      settings.storageGB = 128
      settings.selection = InstanceSelection(id: UUID())
      let restored = try JSONDecoder().decode(
        RuntimeConfiguration.self, from: try JSONEncoder().encode(settings))
      #expect(restored.selection == settings.selection && restored.storageGB == 128)
      settings.images = URL(filePath: "/tmp/images")
      #expect(settings.selection == nil && settings.storageGB == 128)
    }

    @Test func settingsFromBeforeThisLayoutStillOpen() throws {
      let id = UUID()
      let saved = """
        {"mode":"managed","cpus":6,"memoryMiB":4096,"displayWidth":720,"displayHeight":1280,
         "refreshRate":60,"requestedSizeGiB":96,"selection":{"id":"\(id.uuidString)","dataSizeGiB":32,"digest":"abc"}}
        """
      let settings = try JSONDecoder().decode(RuntimeConfiguration.self, from: Data(saved.utf8))
      #expect(settings.selection == InstanceSelection(id: id) && settings.cpus == 6)
      #expect(settings.storageGB == 64)
    }

    @Test func settingsKeepChosenNumbersAndFollowTheMacOtherwise() throws {
      let mac = MachineDefaults(performanceCores: 6, maximumCPUs: 64, memoryBytes: 36 << 30)
      func opened(_ numbers: String) throws -> RuntimeConfiguration {
        let saved = """
          {"mode":"managed",\(numbers),"displayWidth":720,"displayHeight":1280,"refreshRate":60}
          """
        var settings = try JSONDecoder().decode(RuntimeConfiguration.self, from: Data(saved.utf8))
        settings.follow(mac)
        return settings
      }
      func reopened(_ settings: RuntimeConfiguration) throws -> RuntimeConfiguration {
        var copy = try JSONDecoder().decode(
          RuntimeConfiguration.self, from: try JSONEncoder().encode(settings))
        copy.follow(mac)
        return copy
      }

      var old = try opened(#""cpus":4,"memoryMiB":4096"#)
      #expect(old.cpus == 6 && old.memoryMiB == 9216)
      #expect(old.cpusFollowMac && old.memoryFollowsMac)
      #expect(try reopened(old) == old)

      let chosen = try opened(#""cpus":8,"memoryMiB":6144"#)
      #expect(chosen.cpus == 8 && chosen.memoryMiB == 6144)
      #expect(!chosen.cpusFollowMac && !chosen.memoryFollowsMac)

      // A number other than this Mac's is a choice, and it stays one.
      let cpus = RuntimeConfiguration.macCPUs + 1
      let memory = RuntimeConfiguration.macMemoryMiB + 1024
      old.cpus = cpus
      old.memoryMiB = memory
      #expect(!old.cpusFollowMac && !old.memoryFollowsMac)
      let kept = try reopened(old)
      #expect(kept.cpus == cpus && kept.memoryMiB == memory)
    }

    /// Through `saved()`, which is where an unmarked record meets this Mac.
    @Test(arguments: [
      ("runtimeConfiguration", false), ("testRuntimeConfiguration", true),
      ("runtimeConfiguration", true),
    ])
    func openingAnOldRecordFollowsThisMac(key: String, testing: Bool) throws {
      let suite = "EmulatteTests.\(UUID().uuidString)"
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let record = """
        {"mode":"managed","cpus":4,"memoryMiB":4096,"displayWidth":720,"displayHeight":1280,
         "refreshRate":60}
        """
      defaults.set(Data(record.utf8), forKey: key)
      let saved = try #require(RuntimeConfiguration.saved(testing: testing, in: defaults))
      #expect(saved.cpusFollowMac && saved.memoryFollowsMac)
      #expect(saved.cpus == RuntimeConfiguration.macCPUs)
      #expect(saved.memoryMiB == RuntimeConfiguration.macMemoryMiB)
    }

    /// The field's own function on the record's own numbers.
    @Test func typingTheMacsNumberFollowsItAndAnyOtherIsSet() {
      var settings = RuntimeConfiguration()
      let mac = RuntimeConfiguration.macCPUs
      let other = mac == 1 ? 2 : mac - 1
      func type(_ text: String) -> Bool {
        _ = NumberEntry.apply(text, mac: mac, to: &settings.cpus)
        return settings.cpusFollowMac
      }
      // The same number over a selection, a different one, the same after clearing.
      #expect(type("\(mac)"))
      #expect(!type("\(other)"))
      #expect(type(""))
      #expect(type("\(mac)"))
      // An emptied field on its own, then a stray digit corrected back.
      #expect(!type("\(other)"))
      #expect(type("") && settings.cpus == mac)
      #expect(!type("\(mac)7"))
      #expect(type("\(mac)"))
      #expect(settings.memoryFollowsMac)
    }

    @Test func newSettingsFollowTheMacAndSavingKeepsTheMarks() throws {
      let suite = "EmulatteTests.\(UUID().uuidString)"
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      var settings = RuntimeConfiguration()
      #expect(settings.cpusFollowMac && settings.memoryFollowsMac)
      let other = RuntimeConfiguration.macCPUs + 1
      settings.cpus = other
      settings.save(in: defaults)
      let saved = try #require(RuntimeConfiguration.saved(in: defaults))
      #expect(saved.cpus == other && !saved.cpusFollowMac && saved.memoryFollowsMac)
    }
  #endif
}
