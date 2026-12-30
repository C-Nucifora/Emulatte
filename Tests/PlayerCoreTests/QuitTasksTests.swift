import PlayerCore
import TestSupport
import Testing

@MainActor
struct QuitTasksTests {
  @Test func removalWaitsForTheLastFileTaskEvenAfterCancellation() async throws {
    let tasks = QuitTasks()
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

  @Test func aQuitDeadlineLeavesTheWorkerRunningAndAllowsAnotherWait() async throws {
    let tasks = QuitTasks()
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

  @Test func quittingWaitsForBothGroupsEvenIfOneFinishesFirst() async throws {
    let files = QuitTasks()
    let instances = QuitTasks()
    let (stream, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let previous = Task { for await _ in stream {} }
    let outdated = instances.start { await previous.value }
    outdated.cancel()
    let file = files.start {}
    let wait = Task {
      async let checks: Void = instances.waitForQuit(within: .seconds(60))
      await files.waitForQuit(within: .seconds(60))
      await checks
      #expect(!instances.busy && !files.busy)
    }
    try await bounded { await file.value }
    #expect(!files.busy && instances.busy)
    release.finish()
    try await bounded { await wait.value }
  }
}
