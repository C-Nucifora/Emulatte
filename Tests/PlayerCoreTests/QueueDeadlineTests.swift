import Testing
import TestSupport

@testable import EngineClient

@Suite("Deadlines off Swift's threads", .timeLimit(.minutes(1)))
struct QueueDeadlineTests {
  @Test func aCancelledDeadlineNeverFires() {
    let deadline = ManualDeadline()
    let cancelled = QueueDeadline.$schedule.withValue(deadline.schedule) {
      QueueDeadline(after: .milliseconds(10)) { Issue.record("Cancelled deadline fired") }
    }
    #expect(deadline.limit == .milliseconds(10))
    cancelled.cancel()
    deadline.fire()
  }

  @Test func anUnretainedDeadlineStillFiresOnTheQueue() async throws {
    let (fired, report) = AsyncStream<String>.makeStream()
    _ = QueueDeadline(after: .milliseconds(20)) { report.yield("kept") }
    let first = try await bounded {
      var values = fired.makeAsyncIterator()
      return await values.next()
    }
    #expect(first == "kept")
  }
}
