import Dispatch
import Synchronization
import Testing
import TestSupport

/// An actor whose turns a test can hold back without blocking any thread.
private final class Held: SerialExecutor {
  let queue = DispatchQueue(label: "EmulatteTests.held")

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    let executor = asUnownedSerialExecutor()
    queue.async { job.runSynchronously(on: executor) }
  }
}

@globalActor private actor HeldActor {
  static let shared = HeldActor()
  static let executor = Held()
  nonisolated var unownedExecutor: UnownedSerialExecutor { Self.executor.asUnownedSerialExecutor() }
}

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

  // The actor stays held for longer than the limit, which must not count that time. Load can only
  // lengthen the hold. After it, the work has 2 s to return a number.
  @Test func theLimitStartsWhenTheWorkGetsItsTurn() async throws {
    HeldActor.executor.queue.suspend()
    let caller = Task { try await bounded(.seconds(2)) { @HeldActor in 7 } }
    let (never, release) = stubborn()
    defer { release() }
    await #expect(throws: Unfinished.self) { try await bounded(.seconds(3)) { await never.value } }
    HeldActor.executor.queue.resume()
    let result = try await bounded { await caller.result }
    let value = try result.get()
    #expect(value == 7)
  }
}
