import Dispatch
import Foundation
import Testing
import TestSupport

/// Reports how long a task with nothing to do waits for one of Swift's threads while the other
/// tests run. It judges nothing. The first figure is mostly the queue of tests that all start at
/// once. A stall from tests that hold threads shows in the second.
@Suite("Waiting for a Swift thread")
struct SwiftThreadCostTests {
  @Test func theWorstWaitIsReported() async throws {
    let (figures, report) = AsyncStream<(Duration, Duration)>.makeStream()
    // Its own thread does the timing, so that it sees a stall while every Swift thread is held.
    Thread.detachNewThread {
      let start = ContinuousClock.now
      var worst = Duration.zero
      var later = Duration.zero
      repeat {
        let asked = ContinuousClock.now
        let ran = DispatchSemaphore(value: 0)
        Task.detached { ran.signal() }
        ran.wait() // test-wait-ok Only the thread made for this waits.
        let waited = ContinuousClock.now - asked
        worst = max(worst, waited)
        if asked - start > .seconds(1) { later = max(later, waited) }
        usleep(20_000) // test-wait-ok This paces the samples on its own thread.
      } while ContinuousClock.now - start < .seconds(20)
      report.yield((worst, later))
      report.finish()
    }
    let (worst, later) = try #require(try await bounded(.seconds(120)) {
      var values = figures.makeAsyncIterator()
      return await values.next()
    })
    print("cost: worst wait for a Swift thread \(worst), after the first second \(later)")
  }
}
