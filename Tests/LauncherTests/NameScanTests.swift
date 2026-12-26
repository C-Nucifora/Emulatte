import Dispatch
import Foundation
import Synchronization
import Testing
import TestSupport

@testable import AppLaunchers

@Suite("A search that may never end", .timeLimit(.minutes(1)))
struct NameScanTests {
  /// Blocks the search, like a volume that doesn't answer.
  private final class Volume: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let timedOut = Mutex(false)
    let looks = Mutex(0)
    func look() {
      looks.withLock { $0 += 1 }
      // The worker belongs to the global queue. Free it even if the
      // waiting test cannot get a thread to run its cleanup.
      if semaphore.wait(timeout: .now() + 45) == .timedOut {
        timedOut.withLock { $0 = true }
      }
    }
    func answer() {
      semaphore.signal()
      #expect(!timedOut.withLock { $0 }, "The test never released the disk.")
    }

    /// A clock that stands still until the search waits for this volume.
    var clock: @Sendable () -> SuspendingClock.Instant {
      let start = SuspendingClock.now
      return { self.looks.withLock { $0 } == 0 ? start : start + .seconds(5) }
    }
  }

  /// The search itself uses the global queue. Its caller needs a separate
  /// thread. A timeout stops waiting for that thread, but cannot stop a search.
  private func names(
    _ scan: NameScan, within limit: Duration, isWanted: @escaping @Sendable () -> Bool = { true },
    now: (@Sendable () -> SuspendingClock.Instant)? = nil,
    search: @escaping @Sendable ((String) -> Void) -> Void
  ) async throws -> NameScan.Found {
    let start = SuspendingClock.now
    return try await bounded {
      await withCheckedContinuation { continuation in
        Thread.detachNewThread {
          continuation.resume(returning:
            scan.names(within: limit, isWanted: isWanted, now: now ?? { start }, search: search))
        }
      }
    }
  }

  @Test func aSearchThatEndsIsComplete() async throws {
    let scan = NameScan()
    for name in ["Notes", "Chess"] {
      let found = try await names(scan, within: .seconds(30)) { $0(name) }
      #expect(found == .init(names: [name], isComplete: true))
    }
  }

  @Test func whatWasFoundInTimeCountsAndTheRestIsUnknown() async throws {
    let scan = NameScan()
    let volume = Volume()
    defer { volume.answer() }
    let search: @Sendable ((String) -> Void) -> Void = { add in
      add("Notes")
      volume.look()
      add("Chess")
    }
    let clock = volume.clock
    let start = clock()
    let found = try await names(scan, within: .seconds(5), now: clock, search: search)
    #expect(found == .init(names: ["Notes"], isComplete: false))
    // The time is over already, so the next one doesn't wait again or start another.
    for _ in 0..<5 {
      #expect(try await names(scan, within: .seconds(5), now: clock, search: search) == found)
    }
    #expect(volume.looks.withLock { $0 } == 1)
    // The volume is back. Whoever asks then gets everything.
    volume.answer()
    volume.answer()
    let whole = try await names(scan, within: .seconds(5), now: { start }, search: search)
    #expect(whole == .init(names: ["Notes", "Chess"], isComplete: true))
  }

  /// Remove All Data must not wait for a volume.
  @Test func aStopEndsTheWaitAtOnce() async throws {
    let scan = NameScan()
    let volume = Volume()
    defer { volume.answer() }
    let isWanted = Mutex(true)
    let waiting = Task {
      try await names(scan, within: .seconds(50), isWanted: { isWanted.withLock { $0 } }) { _ in
        volume.look()
      }
    }
    try await bounded {
      while volume.looks.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(1)) }
    }
    isWanted.withLock { $0 = false }
    #expect(try await waiting.value == .init(names: [], isComplete: false))
  }
}
