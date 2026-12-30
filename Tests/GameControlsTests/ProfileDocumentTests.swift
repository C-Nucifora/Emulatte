import Foundation
import Testing
import TestSupport

@testable import GameControls

@MainActor
@Suite("Controls editor files")
struct ProfileDocumentTests {
  private let root = FileManager.default.temporaryDirectory.appending(
    path: "editor-\(UUID().uuidString)", directoryHint: .isDirectory)
  private let package = "org.example.game"
  private let saved = ControlProfile(name: "Saved")
  private let edited = ControlProfile(name: "Edited")

  private var files: ProfileFiles {
    ProfileFiles(
      package: package, title: "Game", profiles: ProfileStore(folder: root),
      drafts: ProfileStore(folder: root.appending(path: "Drafts"), bundled: [:]))
  }

  private func open() async -> ProfileDocument {
    let files = files
    return ProfileDocument(files: files, contents: await files.openEditor())
  }

  private func remove() { try? FileManager.default.removeItem(at: root) }

  @Test(arguments: [true, false])
  func recoveryLastsUntilSaveOrRevert(save: Bool) async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let original = await open()
      original.history.change(to: edited)
      try await original.keepUnsavedChanges()
      // A crash right after opening the editor leaves the draft on disk.
      let first = await open()
      #expect(first.history.current == edited && first.hasUnsavedChanges)
      let reopened = await open()
      #expect(reopened.history.current == edited && reopened.message != nil)
      #expect(reopened.history.saved == saved)
      var applied: ControlProfile?
      if save { reopened.save { applied = $0 } } else { reopened.revert() }
      // Android can stop in the middle of either operation.
      #expect(reopened.pending != nil)
      try await reopened.keepUnsavedChanges()
      #expect(applied == (save ? edited : nil))
      #expect(!reopened.hasUnsavedChanges)
      let next = await open()
      #expect(next.history.current == (save ? edited : saved))
      #expect(!next.hasUnsavedChanges && next.message == nil)
      try await first.keepUnsavedChanges()
      #expect(await files.openEditor().draft == nil)
    }
  }

  @Test func failedSaveLeavesBothFilesAlone() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      try await files.keepDraft(edited, replacing: nil)
      let document = await open()
      document.history.change(
        to: ControlProfile(name: "Bad", controls: [tapButton("a", 2, 0, .key(1))]))
      document.save { _ in Issue.record("A failed save reached the game") }
      let success = await document.pending?.value
      #expect(success == false && document.hasUnsavedChanges)
      #expect(document.message != nil)
      let reopened = await open()
      #expect(reopened.history.saved == saved && reopened.history.current == edited)
    }
  }

  @Test(arguments: [true, false])
  func anOlderWindowCannotOverwriteANewerSave(stored: Bool) async throws {
    defer { remove() }
    try await bounded { @MainActor in
      if stored { try await files.save(saved) }
      let first = await open()
      let second = await open()
      first.history.change(to: edited)
      let macro = Control.make(.macro, id: "dash", at: point(0.4, 0.6))
      let newer = ControlProfile(name: "Game", controls: [macro])
      second.history.change(to: newer)
      second.save { _ in }
      try await second.keepUnsavedChanges()

      first.save { _ in Issue.record("A conflicting save reached the game") }
      try await first.keepUnsavedChanges()
      #expect(first.message != nil && first.hasUnsavedChanges)
      let reopened = await open()
      #expect(reopened.history.current == edited && reopened.history.saved == newer)
      reopened.history.undo()
      #expect(reopened.history.current == newer)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func aRejectedSaveSurvivesDraftCleanup(undo: Bool, cleanupFirst: Bool) async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      try await files.keepDraft(edited, replacing: nil)
      let first = await open()
      let second = await files.openEditor()
      let draft = try #require(second.draft)
      let newer = ControlProfile(name: "Newer")
      // The other editor writes the profile and removes its draft in separate steps.
      try await files.save(newer, ifUnchangedFrom: second.savedFile)
      if cleanupFirst { try await files.discard(draft) }

      if undo { first.history.undo() }
      first.save { _ in Issue.record("A conflicting save reached the game") }
      try await first.keepUnsavedChanges()
      #expect(first.message != nil && first.hasUnsavedChanges)
      if !cleanupFirst { try await files.discard(draft) }
      let reopened = await open()
      #expect(reopened.history.saved == newer)
      #expect(reopened.history.current == (undo ? saved : edited))
    }
  }

  @Test func aPresetCanBeSavedAndUpdatedWithoutAConflict() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      let preset = ProfileFiles(
        package: package, title: "Game",
        profiles: ProfileStore(folder: root, bundled: [package: saved]),
        drafts: ProfileStore(folder: root.appending(path: "Drafts"), bundled: [:]))
      let document = ProfileDocument(files: preset, contents: await preset.openEditor())
      #expect(document.canSave && document.history.saved == saved)
      document.save { _ in }
      let stored = await document.pending?.value
      #expect(stored == true && !document.canSave)
      document.history.change(to: edited)
      // A second editor saved the same result before this one.
      try await files.save(edited)
      document.save { _ in }
      let accepted = await document.pending?.value
      #expect(accepted == true && !document.hasUnsavedChanges)
      #expect(try await files.load(legacyData: nil) == edited)
    }
  }

  @Test func anOlderWindowDoesNotRecreateDeletedControls() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let document = await open()
      document.history.change(to: edited)
      let store = ProfileStore(folder: root)
      #expect(try store.delete(for: package))
      document.save { _ in Issue.record("The deleted controls came back") }
      try await document.keepUnsavedChanges()
      #expect(document.message != nil && document.hasUnsavedChanges)
      #expect(try store.userProfile(for: package) == nil)
      #expect(await files.openEditor().draft?.profile == edited)
    }
  }

  @Test func anEditorCanRepairOnlyAfterOpeningTheDamagedProfile() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let earlier = await open()
      let url = root.appending(path: "\(package).json")
      let damaged = Data("damaged".utf8)
      try damaged.write(to: url)
      earlier.history.change(to: edited)
      earlier.save { _ in Issue.record("Unexpectedly replaced a damaged profile") }
      let replaced = await earlier.pending?.value
      #expect(replaced == false && earlier.hasUnsavedChanges)
      #expect(try Data(contentsOf: url) == damaged)

      let repair = await open()
      #expect(repair.message != nil)
      repair.history.change(to: edited)
      repair.save { _ in }
      let repaired = await repair.pending?.value
      #expect(repaired == true)
      #expect(try await files.load(legacyData: nil) == edited)
    }
  }

  @Test(arguments: [true, false])
  func repairRequiresTheSameDamagedFile(atomic: Bool) async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let url = root.appending(path: "\(package).json")
      try Data("first".utf8).write(to: url)
      let document = await open()
      document.history.change(to: edited)
      let other = Data("later".utf8)
      try other.write(to: url, options: atomic ? .atomic : [])
      document.save { _ in Issue.record("Overwrote a different damaged file") }
      let accepted = await document.pending?.value
      #expect(accepted == false && document.hasUnsavedChanges)
      #expect(try Data(contentsOf: url) == other)
    }
  }

  @Test(arguments: [true, false])
  func exportingAfterAConflictLeavesTheSavedFileAlone(removed: Bool) async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let document = await open()
      document.history.change(to: edited)
      let store = ProfileStore(folder: root)
      let other = ControlProfile(name: "Other")
      if removed { try store.delete(for: package) } else { try store.save(other, for: package) }
      document.save { _ in Issue.record("Saved over a conflict") }
      let saved = await document.pending?.value
      #expect(saved == false)
      document.exportProfile(to: root.appending(path: "\(package).json"))
      let exported = await document.pending?.value
      #expect(exported == false && document.hasUnsavedChanges)
      #expect(try store.userProfile(for: package) == (removed ? nil : other))
    }
  }

  @Test func aLaterEditDoesNotGetMarkedSavedOrLostAtShutdown() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      let document = await open()
      document.history.change(to: saved)
      document.save { _ in }
      document.history.change(to: edited)
      try await document.keepUnsavedChanges()
      let reopened = await open()
      #expect(reopened.history.saved == saved && reopened.history.current == edited)
      #expect(reopened.hasUnsavedChanges)
    }
  }

  @Test(arguments: [true, false])
  func aDecisionInAnOlderWindowLeavesTheNewerDraft(save: Bool) async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.keepDraft(edited, replacing: nil)
      let first = await open()
      let second = await open()
      let newer = ControlProfile(name: "Newer")
      second.history.change(to: newer)
      try await second.keepUnsavedChanges()
      if save { first.save { _ in } } else { first.revert() }
      try await first.keepUnsavedChanges()
      #expect(await files.openEditor().draft?.profile == newer)
    }
  }

  @Test func aFailedDraftReadIsReportedAndNeverTreatedAsPermissionToReplace() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      try await files.keepDraft(edited, replacing: nil)
      let url = root.appending(path: "Drafts/\(package).json")
      let damaged = Data("damaged".utf8)
      try damaged.write(to: url)
      let document = await open()
      #expect(document.message != nil && document.history.current == saved)
      document.history.change(to: edited)
      await #expect(throws: ProfileStoreError.changed) { try await document.keepUnsavedChanges() }
      #expect(try Data(contentsOf: url) == damaged)
    }
  }

  @Test(arguments: [true, false])
  func retryingDraftRemovalAfterStorageReturns(save: Bool) async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      try await files.keepDraft(edited, replacing: nil)
      let document = await open()
      let url = root.appending(path: "Drafts/\(package).json")
      let offline = root.appending(path: "Offline")
      let manager = FileManager.default
      try manager.moveItem(at: url, to: offline)
      try Data().write(to: url)
      if save { document.save { _ in } } else { document.revert() }
      let first = await document.pending?.value
      #expect(first == false && document.message != nil)
      #expect(document.history.current == edited && document.hasUnsavedChanges == !save)

      try manager.removeItem(at: url)
      try manager.moveItem(at: offline, to: url)
      if save {
        document.history.change(to: saved)
        document.save { _ in }
      } else {
        document.revert()
      }
      let retried = await document.pending?.value
      #expect(retried == true && !document.hasUnsavedChanges)
      let reopened = await open()
      #expect(reopened.history.current == saved && !reopened.hasUnsavedChanges)
    }
  }

  @Test func retryingCleanupDoesNotSaveOverAnotherWindow() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.keepDraft(edited, replacing: nil)
      let document = await open()
      let url = root.appending(path: "Drafts/\(package).json")
      let offline = root.appending(path: "Offline")
      try FileManager.default.moveItem(at: url, to: offline)
      try Data().write(to: url)
      document.save { _ in }
      let first = await document.pending?.value
      #expect(first == false && !document.hasUnsavedChanges && document.canSave)
      #expect(document.message?.contains("Click Save") == true)
      try FileManager.default.removeItem(at: url)
      try FileManager.default.moveItem(at: offline, to: url)
      try await files.save(saved)
      document.save { _ in Issue.record("Cleanup reapplied the old layout") }
      let retried = await document.pending?.value
      #expect(retried == true && document.message == nil && !document.canSave)
      let reopened = await open()
      #expect(reopened.history.current == saved && !reopened.hasUnsavedChanges)
    }
  }

  @Test func aCleanupFailureDoesNotTrapTheUserInASavedDocument() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.keepDraft(edited, replacing: nil)
      let document = await open()
      let url = root.appending(path: "Drafts/\(package).json")
      let damaged = Data("damaged".utf8)
      try damaged.write(to: url)
      document.save { _ in }
      let success = await document.pending?.value
      #expect(success == false && document.message != nil)
      #expect(!document.hasUnsavedChanges)
      #expect(try await files.load(legacyData: nil) == edited)
      #expect(try Data(contentsOf: url) == damaged)
    }
  }

  @Test func aLargeProfileIsPreservedBeforeTheEditorReplacesIt() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let url = root.appending(path: "\(package).json")
      let original = Data(repeating: 32, count: ControlLimits.fileBytes + 1)
      try original.write(to: url)
      let copy = root.appending(path: "recovered")
      var store = ProfileStore(folder: root)
      store.recoverOversized = { source, _, replace in
        try FileManager.default.moveItem(at: source, to: copy)
        try replace()
        return true
      }
      let controls = ProfileFiles(
        package: package, title: "Game", profiles: store,
        drafts: ProfileStore(folder: root.appending(path: "Drafts"), bundled: [:]))
      let document = ProfileDocument(files: controls, contents: await controls.openEditor())
      #expect(document.message?.contains("Recovered Settings") == true)
      #expect(!FileManager.default.fileExists(atPath: copy.path))
      document.history.change(to: edited)
      document.save { _ in }
      let saved = await document.pending?.value
      #expect(saved == true && !document.hasUnsavedChanges)
      #expect(try store.userProfile(for: package) == edited)
      #expect(try Data(contentsOf: copy) == original)
    }
  }

  @Test func exportsCannotClaimAnotherGamesProfileOrDraft() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      let drafts = root.appending(path: "Drafts")
      try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
      let alias = root.appending(path: "Alias")
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: drafts)
      for folder in [root, drafts, alias] {
        let url = folder.appending(path: "org.example.other.json")
        await #expect(throws: ProfileStoreError.exportToProfile) {
          try await files.export(edited, to: url)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
      }
    }
  }

  @Test func importAndExportDoNotReplaceTheSavedProfile() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let backup = root.appending(path: "Backups")
      try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
      let url = backup.appending(path: "\(package).json")
      let document = await open()
      document.history.change(to: edited)
      document.exportProfile(to: url)
      _ = await document.pending?.value
      let next = await open()
      next.importProfile(from: url)
      _ = await next.pending?.value
      #expect(next.history.current == edited && next.history.saved == saved)
      #expect(try await files.load(legacyData: nil) == saved)
    }
  }

  @Test func anUnreadableVersionLeavesExportAvailable() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let url = root.appending(path: "\(package).json")
      let nested = String(repeating: "[", count: 64) + "0" + String(repeating: "]", count: 64)
      let original = Data(#"{"version":4,"future":\#(nested)}"#.utf8)
      try original.write(to: url)
      let contents = await files.openEditor()
      #expect(contents.savedFile == .unavailable && contents.problem?.contains("Export") == true)
      let document = ProfileDocument(files: files, contents: contents)
      document.history.change(to: edited)
      document.save { _ in Issue.record("The newer layout was replaced") }
      _ = await document.pending?.value
      #expect(document.hasUnsavedChanges)
      #expect(try Data(contentsOf: url) == original)
      let backup = root.appending(path: "Backups", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
      let target = backup.appending(component: "\(package).json")
      document.exportProfile(to: target)
      _ = await document.pending?.value
      #expect(try ProfileStore.read(from: target) == edited)
    }
  }

  @Test func concurrentMigrationsBothLoadTheWinningLayout() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      let first = [LegacyTouchBinding(keyCode: 49, label: "Jump", x: 0.5, y: 0.7)]
      let second = [LegacyTouchBinding(keyCode: 13, label: "Go", x: 0.3, y: 0.2)]
      let files = files
      async let one = files.load(legacyData: JSONEncoder().encode(first))
      async let two = files.load(legacyData: JSONEncoder().encode(second))
      let (left, right) = try await (one, two)
      #expect(left == right)
      #expect(
        left == ControlProfile(name: "Game", legacy: first)
          || left == ControlProfile(name: "Game", legacy: second))
      #expect(try await files.load(legacyData: Data("broken".utf8)) == left)
    }
  }
}
