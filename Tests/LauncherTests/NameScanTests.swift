import Dispatch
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
  }

  /// Off Swift's own threads, because it blocks.
  private func names(
    _ scan: NameScan, within limit: Duration, isWanted: @escaping @Sendable () -> Bool = { true },
    search: @escaping @Sendable ((String) -> Void) -> Void
  ) async -> NameScan.Found {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(returning: scan.names(within: limit, isWanted: isWanted, search: search))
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
    let found = await names(scan, within: .milliseconds(300), search: search)
    #expect(found == .init(names: ["Notes"], isComplete: false))
    // The time is over already, so the next one doesn't wait again or start another.
    let start = SuspendingClock.now
    for _ in 0..<5 {
      #expect(await names(scan, within: .milliseconds(300), search: search) == found)
    }
    #expect(SuspendingClock.now - start < .milliseconds(290) * 5)
    #expect(volume.looks.withLock { $0 } == 1)
    // The volume is back. Whoever asks then gets everything.
    volume.answer()
    volume.answer()
    let whole = await names(scan, within: .seconds(30), search: search)
    #expect(whole == .init(names: ["Notes", "Chess"], isComplete: true))
  }

  /// Remove All Data must not wait for a volume.
  @Test func aStopEndsTheWaitAtOnce() async throws {
    let scan = NameScan()
    let volume = Volume()
    defer { volume.answer() }
    let isWanted = Mutex(true)
    let start = SuspendingClock.now
    let waiting = Task {
      await names(scan, within: .seconds(50), isWanted: { isWanted.withLock { $0 } }) { _ in
        volume.look()
      }
    }
    while volume.looks.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(1)) }
    isWanted.withLock { $0 = false }
    #expect(await waiting.value == .init(names: [], isComplete: false))
    #expect(SuspendingClock.now - start < .seconds(10))
  }
}
