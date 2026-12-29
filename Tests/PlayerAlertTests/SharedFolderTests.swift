import TestSupport
import Testing

@testable import Emulatte

@MainActor
struct SharedFolderTests {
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
