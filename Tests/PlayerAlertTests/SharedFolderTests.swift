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
    #expect(!model.hasUnconfirmedSave)
    let first = try #require(model.failures.first)
    let file = URL(filePath: "/Shared/notes.txt")
    let previous = URL(filePath: "/Temporary/notes.txt")
    let save = GuestClient.UnconfirmedSave(file: file, original: previous)
    folder.onUnconfirmedSave?(save)
    #expect(model.hasUnconfirmedSave)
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
    #expect(!model.hasUnconfirmedSave)
    #expect(model.failures.isEmpty)
  }

  @Test func aFailedRecoveryDoesNotOfferAMissingPath() throws {
    let model = LibraryModel(lock: nil)
    let file = URL(filePath: "/Shared/notes.txt")
    model.sharedFolder.onUnconfirmedSave?(.init(file: file, original: nil))
    #expect(model.hasUnconfirmedSave)
    let warning = try #require(model.failures.first)
    #expect(warning.recovery == nil)
    #expect(warning.message.contains(file.path))
    #expect(warning.message.contains("couldn’t keep the previous version"))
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
      model.sharedFolder.onUnconfirmedSave?(
        .init(file: URL(filePath: "/Shared/save"), original: URL(filePath: "/Temporary/save")))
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
      model.sharedFolder.onUnconfirmedSave?(
        .init(file: URL(filePath: "/Shared/save"), original: previous))
      return true
    }
    #expect(reply == .terminateCancel)
    #expect(!model.session.quitPending)
    let warning = try #require(model.failures.first)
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
