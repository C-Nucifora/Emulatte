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
      try await document.keepUnsavedChanges()
      #expect(try Data(contentsOf: url) == damaged)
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

  @Test func importAndExportDoNotReplaceTheSavedProfile() async throws {
    defer { remove() }
    try await bounded { @MainActor in
      try await files.save(saved)
      let url = root.appending(path: "Export.json")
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
