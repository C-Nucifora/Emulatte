import AppKit
import Foundation
import TestSupport
import Testing

@testable import Emulatte
@testable import PlayerCore

@MainActor
struct SharedFolderTests {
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
    let save = GuestClient.UnconfirmedSave(file: file, original: previous)
    folder.onSaveWarning?(save.warning)
    #expect(model.hasSharedSaveWarning)
    #expect(!folder.finish(old, status: save.localizedDescription))
    #expect(folder.status == nil)
    #expect(folder.state == .choosing)
    folder.disconnect()
    #expect(model.failures == [first])
    model.dismissFailure(first)
    let warning = try #require(model.failures.first)
    #expect(warning.recovery == .reveal(previous))
    #expect(warning.message.contains(previous.path))
    #expect(warning.message.contains(file.path))
    #expect(presented == 2)
    model.dismissFailure(warning)
    #expect(!model.hasSharedSaveWarning)
    #expect(model.failures.isEmpty)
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
      .init(file: file, original: nil, reason: .conflict(folder: folder)))
    let warning = try #require(model.failures.first)
    #expect(model.hasSharedSaveWarning)
    #expect(warning.message.contains(file.path))
    #expect(!warning.message.contains("/Temporary/Replacement/notes.txt"))
    #expect(warning.message.contains("/Temporary/Replacement") == found)
    #expect(warning.message.contains("couldn’t locate") == !found)
    #expect(warning.recovery == folder.map(LibraryFailure.Recovery.reveal))
  }

  @Test func confirmedSaveWarningsOfferOnlyKnownPaths() throws {
    let model = LibraryModel(lock: nil)
    let file = URL(filePath: "/Shared/notes.txt")
    let previous = URL(filePath: "/Temporary/notes.txt")
    model.sharedFolder.onSaveWarning?(.init(file: file, original: nil, reason: .macEdit))
    model.sharedFolder.onSaveWarning?(.init(file: file, original: previous, reason: .cleanup))
    let edit = try #require(model.failures.first)
    #expect(edit.recovery == nil)
    #expect(edit.message.contains("couldn’t keep the previous version"))
    model.dismissFailure(edit)
    #expect(model.hasSharedSaveWarning)
    let cleanup = try #require(model.failures.first)
    #expect(cleanup.title.contains("couldn’t remove"))
    #expect(cleanup.message.contains(previous.path))
    #expect(cleanup.recovery == .reveal(previous))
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
          file: URL(filePath: "/Shared/save"), original: URL(filePath: "/Temporary/save"),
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
    #expect(warning.recovery == .reveal(URL(filePath: "/Temporary/save")))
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
        .init(file: URL(filePath: "/Shared/save"), original: previous, reason: .macEdit))
      return true
    }
    #expect(reply == .terminateCancel)
    #expect(!model.session.quitPending)
    let warning = try #require(model.failures.first)
    #expect(warning.title.contains("Mac app"))
    #expect(warning.message.contains(previous.path))
    #expect(!warning.message.contains("didn’t confirm"))
    #expect(warning.recovery == .reveal(previous))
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
