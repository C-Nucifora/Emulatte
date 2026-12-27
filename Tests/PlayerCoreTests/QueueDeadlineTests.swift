import Testing
import TestSupport

@testable import EngineClient

@Suite("Deadlines off Swift's threads", .timeLimit(.minutes(1)))
struct QueueDeadlineTests {
  /// Both run on one queue in the order they are due, so the second firing shows that the first
  /// had its turn.
  @Test func aCancelledDeadlineNeverFires() async throws {
    let (fired, report) = AsyncStream<String>.makeStream()
    let cancelled = QueueDeadline(after: .milliseconds(10)) { report.yield("cancelled") }
    cancelled.cancel()
    _ = QueueDeadline(after: .milliseconds(20)) { report.yield("kept") }
    let first = try await bounded {
      var values = fired.makeAsyncIterator()
      return await values.next()
    }
    #expect(first == "kept")
  }
}
