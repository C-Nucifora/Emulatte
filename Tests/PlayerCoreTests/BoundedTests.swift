import Synchronization
import Testing
import TestSupport

@Suite("Bounded waits", .timeLimit(.minutes(1)))
struct BoundedTests {
  /// Work that no cancellation ends, until the test releases it.
  private func stubborn() -> (work: Task<Void, Never>, release: @Sendable () -> Void) {
    let (gate, release) = AsyncStream<Void>.makeStream()
    return (Task.detached { for await _ in gate {} }, { release.finish() })
  }

  // The inner limits are longer than the outer one, so only the cancellation can end them in time.
  @Test func aCancelledCallerIsReleasedAndTheWorkIsNotAwaited() async throws {
    let (hung, release) = stubborn()
    defer { release() }
    let finished = Mutex(false)
    let (started, signal) = AsyncStream<Void>.makeStream()
    let caller = Task {
      try await bounded(.seconds(600)) {
        signal.yield()
        await hung.value
        finished.withLock { $0 = true }
      }
    }
    var entries = started.makeAsyncIterator()
    try #require(await entries.next() != nil)
    caller.cancel()
    let result = try await bounded { await caller.result }
    #expect(throws: Unfinished.self) { try result.get() }
    #expect(!finished.withLock { $0 })
  }

  @Test func aCallerThatWasAlreadyCancelledDoesNotWait() async throws {
    let (hung, release) = stubborn()
    defer { release() }
    let caller = Task {
      let (never, _) = AsyncStream<Void>.makeStream()
      for await _ in never {}
      try await bounded(.seconds(600)) { await hung.value }
    }
    caller.cancel()
    let result = try await bounded { await caller.result }
    #expect(throws: Unfinished.self) { try result.get() }
  }

  @Test func workThatHasToFinishIsWaitedForThroughCancellation() async throws {
    let (hung, release) = stubborn()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let caller = Task {
      try await bounded(throughCancellation: true) {
        signal.yield()
        await hung.value
        return 7
      }
    }
    var entries = started.makeAsyncIterator()
    try #require(await entries.next() != nil)
    caller.cancel()
    release()
    let result = try await bounded { await caller.result }
    let value = try result.get()
    #expect(value == 7)
  }
}
