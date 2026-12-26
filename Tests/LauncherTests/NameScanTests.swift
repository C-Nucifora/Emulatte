import Dispatch
import Foundation
import Synchronization
import Testing

@testable import AppLaunchers

@Suite("A search that may never end", .timeLimit(.minutes(1)))
struct NameScanTests {
  /// Blocks the search, like a volume that doesn't answer.
  private final class Volume: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    let looks = Mutex(0)
    func look() {
      looks.withLock { $0 += 1 }
      semaphore.wait()
    }
    func answer() { semaphore.signal() }

    /// A clock that stands still until the search waits for this volume.
    var clock: @Sendable () -> SuspendingClock.Instant {
      let start = SuspendingClock.now
      return { self.looks.withLock { $0 } == 0 ? start : start + .seconds(5) }
    }
  }

  /// On a thread of its own, because it blocks. The shared queues can run out.
  private func names(
    _ scan: NameScan, within limit: Duration, isWanted: @escaping @Sendable () -> Bool = { true },
    now: @escaping @Sendable () -> SuspendingClock.Instant = { .now },
    search: @escaping @Sendable ((String) -> Void) -> Void
  ) async -> NameScan.Found {
    await withCheckedContinuation { continuation in
      Thread.detachNewThread {
        continuation.resume(returning:
          scan.names(within: limit, isWanted: isWanted, now: now, search: search))
      }
    }
  }

  @Test func aSearchThatEndsIsComplete() async {
    let scan = NameScan()
    for name in ["Notes", "Chess"] {
      let found = await names(scan, within: .seconds(30)) { $0(name) }
      #expect(found == .init(names: [name], isComplete: true))
    }
  }

  @Test func whatWasFoundInTimeCountsAndTheRestIsUnknown() async throws {
    let scan = NameScan()
    let volume = Volume()
    let search: @Sendable ((String) -> Void) -> Void = { add in
      add("Notes")
      volume.look()
      add("Chess")
    }
    let clock = volume.clock
    let found = await names(scan, within: .seconds(5), now: clock, search: search)
    #expect(found == .init(names: ["Notes"], isComplete: false))
    // The time is over already, so the next one doesn't wait again or start another.
    for _ in 0..<5 {
      #expect(await names(scan, within: .seconds(5), now: clock, search: search) == found)
    }
    #expect(volume.looks.withLock { $0 } == 1)
    // The volume is back. Whoever asks then gets everything.
    volume.answer()
    volume.answer()
    let whole = await names(scan, within: .seconds(5), now: { .now - .seconds(3600) }, search: search)
    #expect(whole == .init(names: ["Notes", "Chess"], isComplete: true))
  }

  /// Remove All Data must not wait for a volume.
  @Test func aStopEndsTheWaitAtOnce() async throws {
    let scan = NameScan()
    let volume = Volume()
    defer { volume.answer() }
    let isWanted = Mutex(true)
    let waiting = Task {
      await names(scan, within: .seconds(50), isWanted: { isWanted.withLock { $0 } }) { _ in
        volume.look()
      }
    }
    while volume.looks.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(1)) }
    isWanted.withLock { $0 = false }
    #expect(await waiting.value == .init(names: [], isComplete: false))
  }
}
