import AppKit
import Foundation
import TestSupport
import Testing

@testable import Emulatte
@testable import PlayerCore

@MainActor
struct SharedFolderTests {
  // Alerts and quit prompts use synthetic paths. Finder tests use the identity of a real item.
  private func placeholder(_ url: URL) -> FolderRecoveryLocation {
    FolderRecoveryLocation(url, identity: FolderAccess.Identity(stat()))
  }

  private func finderTarget(_ warning: LibraryFailure) -> URL? {
    guard case .reveal(let location) = warning.recovery else { return nil }
    return location.url
  }

  private func recoveryFolder() throws -> URL {
    // Use the same physical path as FolderAccess. Foundation shortens /private/var to /var.
    let files = FileManager.default
    let path = try #require(realpath(files.temporaryDirectory.path, nil))
    defer { free(path) }
    let root = URL(filePath: String(cString: path), directoryHint: .isDirectory)
      .appending(path: UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  @Test func aLateSaveWarningSurvivesDisconnectAndWaitsItsTurn() throws {
    let model = LibraryModel(lock: nil)
    let folder = model.sharedFolder
    var presented = 0
    model.bringForward = { presented += 1 }
    let old = try #require(folder.begin())
    folder.disconnect()
    _ = try #require(folder.begin())
    model.reportUnfinishedFile("Unfinished download")
    #expect(!model.hasSharedSaveWarning)
    let first = try #require(model.failures.first)
    let file = URL(filePath: "/Shared/notes.txt")
    let previous = URL(filePath: "/Temporary/notes.txt")
    let save = GuestClient.UnconfirmedSave(file: file, original: placeholder(previous))
    folder.onSaveWarning?(save.warning)
    #expect(model.hasSharedSaveWarning)
    #expect(!folder.finish(old, status: save.localizedDescription))
    #expect(folder.status == nil)
    #expect(folder.state == .choosing)
    folder.disconnect()
    #expect(model.failures == [first])
    model.dismissFailure(first)
    let warning = try #require(model.failures.first)
    #expect(finderTarget(warning) == previous)
    #expect(warning.message.contains(previous.path))
    #expect(warning.message.contains(file.path))
    #expect(presented == 2)
    model.dismissFailure(warning)
    #expect(!model.hasSharedSaveWarning)
    #expect(model.failures.isEmpty)
    #expect(folder.locations.map(\.url) == [previous])
    #expect(warning.message.contains("Sharing"))
    folder.disconnect()
    _ = try #require(folder.begin())
    #expect(folder.locations.map(\.url) == [previous])
  }

  @Test func aLaterSaveKeepsItsOwnLocationWhenTheFirstWarningArrivesLate() async throws {
    let root = try recoveryFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let model = LibraryModel(lock: nil)
    let folder = model.sharedFolder
    let shared = URL(filePath: "/Shared/notes.txt")
    func save(_ name: String) throws -> GuestClient.SaveWarning {
      let directory = root.appending(path: name)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      let file = directory.appending(path: "notes.txt")
      try Data(name.utf8).write(to: file)
      let identity = try #require(FolderAccess.recoveryIdentity(at: file))
      return GuestClient.UnconfirmedSave(
        file: shared, original: FolderRecoveryLocation(file, identity: identity)
      ).warning
    }
    let first = try save("first")
    let second = try save("second")
    let older = try #require(first.location)
    let newer = try #require(second.location)
    folder.onSaveWarning?(second)
    folder.onSaveWarning?(first)
    #expect(folder.locations == [newer, older])
    for location in [newer, older] {
      let warning = try #require(model.failures.first)
      #expect(warning.recovery == .reveal(location))
      model.dismissFailure(warning)
    }
    #expect(!model.hasSharedSaveWarning)
    var shown: [URL] = []
    await folder.reveal(older) { shown.append($0) }
    folder.hide(older)
    #expect(folder.locations == [newer])
    #expect(try Data(contentsOf: older.url) == Data("first".utf8))
    await folder.reveal(older) { shown.append($0) }
    await folder.reveal(newer) { shown.append($0) }
    #expect(shown == [older.url, newer.url])
  }

  @Test(arguments: [false, true])
  func finderSkipsAMissingOrReusedLocation(directory: Bool) async throws {
    let files = FileManager.default
    let root = try recoveryFolder()
    defer { try? files.removeItem(at: root) }
    let name = root.appending(path: "previous")
    let moved = root.appending(path: "moved")
    func create() throws {
      if directory {
        try files.createDirectory(at: name, withIntermediateDirectories: false)
      } else {
        try Data("notes".utf8).write(to: name)
      }
    }
    try create()
    let model = LibraryModel(lock: nil)
    let folder = model.sharedFolder
    let identity = try #require(FolderAccess.recoveryIdentity(at: name))
    let warning = GuestClient.SaveWarning(
      file: URL(filePath: "/Shared/notes.txt"),
      location: FolderRecoveryLocation(name, identity: identity),
      reason: directory ? .conflict : .macEdit)
    let location = try #require(warning.location)
    try files.moveItem(at: name, to: moved)
    // The location changed before the main thread could even present the alert.
    folder.onSaveWarning?(warning)
    var shown: [URL] = []
    await folder.reveal(location) { shown.append($0) }
    #expect(folder.unavailable.contains(location.id))
    try create()
    await folder.reveal(location) { shown.append($0) }
    #expect(shown.isEmpty)
    try files.removeItem(at: name)
    try files.createSymbolicLink(at: name, withDestinationURL: moved)
    await folder.reveal(location) { shown.append($0) }
    #expect(shown.isEmpty)
    try files.removeItem(at: name)
    try files.moveItem(at: moved, to: name)
    await folder.reveal(location) { shown.append($0) }
    #expect(shown == [name])
    #expect(folder.unavailable.isEmpty)
    folder.hide(location)
    #expect(folder.locations.isEmpty)
    #expect(files.fileExists(atPath: name.path))
  }

  @Test(arguments: [false, true])
  func aFailedRecoveryDoesNotOfferAMissingPath(edited: Bool) throws {
    let model = LibraryModel(lock: nil)
    let file = URL(filePath: "/Shared/notes.txt")
    model.sharedFolder.onSaveWarning?(
      GuestClient.UnconfirmedSave(file: file, original: nil, edited: edited).warning)
    #expect(model.hasSharedSaveWarning)
    let warning = try #require(model.failures.first)
    #expect(warning.recovery == nil)
    #expect(model.sharedFolder.locations.isEmpty)
    #expect(warning.message.contains(file.path))
    #expect(warning.message.contains("couldn’t keep the previous version"))
    #expect(!warning.message.contains("Check the previous version"))
  }

  @Test(arguments: [false, true])
  func aSaveConflictOnlyRevealsAKnownFolder(found: Bool) throws {
    let model = LibraryModel(lock: nil)
    let file = URL(filePath: "/Shared/notes.txt")
    let folder = found ? URL(filePath: "/Temporary/Replacement/") : nil
    model.sharedFolder.onSaveWarning?(
      .init(file: file, location: folder.map(placeholder), reason: .conflict))
    let warning = try #require(model.failures.first)
    #expect(model.hasSharedSaveWarning)
    #expect(warning.message.contains(file.path))
    #expect(!warning.message.contains("/Temporary/Replacement/notes.txt"))
    #expect(warning.message.contains("/Temporary/Replacement") == found)
    #expect(warning.message.contains("couldn’t locate") == !found)
    #expect(finderTarget(warning) == folder)
    #expect(model.sharedFolder.locations.map(\.url) == [folder].compactMap { $0 })
  }

  @Test func confirmedSaveWarningsOfferOnlyKnownPaths() throws {
    let model = LibraryModel(lock: nil)
    let file = URL(filePath: "/Shared/notes.txt")
    let previous = URL(filePath: "/Temporary/notes.txt")
    model.sharedFolder.onSaveWarning?(.init(file: file, location: nil, reason: .macEdit))
    model.sharedFolder.onSaveWarning?(
      .init(file: file, location: placeholder(previous), reason: .cleanup))
    let edit = try #require(model.failures.first)
    #expect(edit.recovery == nil)
    #expect(edit.message.contains("couldn’t keep the previous version"))
    model.dismissFailure(edit)
    #expect(model.hasSharedSaveWarning)
    let cleanup = try #require(model.failures.first)
    #expect(cleanup.title.contains("couldn’t remove"))
    #expect(cleanup.message.contains(previous.path))
    #expect(finderTarget(cleanup) == previous)
    model.dismissFailure(cleanup)
    #expect(!model.hasSharedSaveWarning)
  }

  @Test func removalWaitsForTheLastFileTaskEvenAfterCancellation() async throws {
    let tasks = FileTasks()
    let (stream, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let cleanup = Task { for await _ in stream {} }
    let previous = tasks.start { await cleanup.value }
    previous.cancel()
    #expect(tasks.busy)
    let next = tasks.start {}
    try await bounded { await next.value }
    #expect(tasks.busy)
    release.finish()
    try await bounded { await previous.value }
    #expect(!tasks.busy)
  }

  @Test func quitKeepsTheLibraryOpenForALateSaveWarning() async throws {
    let delegate = LibraryDelegate(lock: nil)
    let model = delegate.model
    var presented = 0
    model.bringForward = { presented += 1 }
    let (stream, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let copy = Task { for await _ in stream {} }
    let worker = model.fileTasks.start {
      await copy.value
      model.sharedFolder.onSaveWarning?(
        .init(
          file: URL(filePath: "/Shared/save"),
          location: placeholder(URL(filePath: "/Temporary/save")),
          reason: .unconfirmed(edited: false)))
    }
    worker.cancel()
    #expect(model.session.phase == .stopped)
    #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
    #expect(model.session.quitPending)
    release.finish()
    try await bounded { await worker.value }
    try await bounded { @MainActor in
      while model.session.quitPending { await Task.yield() }
    }
    let warning = try #require(model.failures.first)
    #expect(finderTarget(warning) == URL(filePath: "/Temporary/save"))
    #expect(presented > 0)
    #expect(delegate.applicationShouldTerminate(.shared) == .terminateCancel)
    model.dismissFailure(warning)
    #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
  }

  @Test func aSaveWarningDuringQuitConfirmationKeepsTheLibraryOpen() throws {
    let delegate = LibraryDelegate(lock: nil)
    let model = delegate.model
    let previous = URL(filePath: "/Temporary/save")
    let reply = delegate.requestQuit(.shared) { _ in
      model.sharedFolder.onSaveWarning?(
        .init(
          file: URL(filePath: "/Shared/save"), location: placeholder(previous), reason: .macEdit))
      return true
    }
    #expect(reply == .terminateCancel)
    #expect(!model.session.quitPending)
    let warning = try #require(model.failures.first)
    #expect(warning.title.contains("Mac app"))
    #expect(warning.message.contains(previous.path))
    #expect(!warning.message.contains("didn’t confirm"))
    #expect(finderTarget(warning) == previous)
    let retry = delegate.requestQuit(.shared) { _ in
      Issue.record("Quit asked again before the warning was dismissed.")
      return true
    }
    #expect(retry == .terminateCancel)
    model.dismissFailure(warning)
    #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
  }

  @Test func aQuitDeadlineLeavesTheWorkerRunningAndAllowsAnotherWait() async throws {
    let tasks = FileTasks()
    let (stream, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let worker = tasks.start { for await _ in stream {} }
    try await bounded { await tasks.waitForQuit(within: .zero) }
    #expect(!worker.isCancelled)
    #expect(tasks.busy)
    let second = tasks.start { release.finish() }
    try await bounded { await tasks.waitForQuit(within: .seconds(60)) }
    #expect(!tasks.busy)
    await worker.value
    await second.value
  }

  @Test func disconnectLetsTheNextSessionChooseBeforeTheOldShareFinishes() throws {
    let folder = SharedFolder(tasks: FileTasks())
    let first = try #require(folder.begin())
    folder.disconnect()
    #expect(!folder.active)

    let next = try #require(folder.begin())
    #expect(!folder.finish(first, status: "Previous folder"))
    #expect(folder.state == .choosing)
    #expect(folder.status == nil)
    folder.stop()
    #expect(folder.begin() == nil)
    #expect(folder.finish(next, status: "Current folder"))
    #expect(!folder.active)
    #expect(folder.status == "Current folder")
    folder.disconnect()
    #expect(folder.status == nil)
  }
}
