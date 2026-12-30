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
    let first = try #require(model.failures.first)
    let file = URL(filePath: "/Shared/notes.txt")
    let previous = URL(filePath: "/Temporary/notes.txt")
    let save = GuestClient.UnconfirmedSave(file: file, original: previous)
    folder.onUnconfirmedSave?(save)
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
    #expect(model.failures.isEmpty)
  }

  @Test func aFailedRecoveryDoesNotOfferAMissingPath() throws {
    let model = LibraryModel(lock: nil)
    let file = URL(filePath: "/Shared/notes.txt")
    model.sharedFolder.onUnconfirmedSave?(.init(file: file, original: nil))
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
