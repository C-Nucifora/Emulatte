import AppLaunchers
import Dispatch
import Synchronization
import Testing

/// Stand-ins for a disk that stalls. The app gives the clean-up five seconds, and
/// these use much shorter times.
@Suite("Launcher clean-up with a deadline", .timeLimit(.minutes(1)))
@MainActor
struct LauncherCleanupTests {
  /// Blocks a background thread until the test opens it.
  private final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let reached = Mutex(false)
    var isReached: Bool { reached.withLock { $0 } }

    func pass() {
      reached.withLock { $0 = true }
      semaphore.wait()
      semaphore.signal()
    }
    func open() { semaphore.signal() }
  }

  private func ledger(_ apps: Set<String> = ["a/A", "b/B"]) -> LauncherLedger {
    var ledger = LauncherLedger()
    _ = ledger.update(apps, instance: "/gone")
    _ = ledger.update(["c/C"], instance: "/kept")
    return ledger
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(1)) }
  }

  @Test func aCleanUpSavesOnlyWhatIsGone() async {
    let cleanup = LauncherCleanup()
    var saved = ledger()
    let moved = Mutex<Set<String>>([])
    await cleanup.run(
      saved, within: .seconds(20), isDeleted: { $0 == "/gone" },
      removeLauncher: { instance, id in moved.withLock { _ = $0.insert(instance + " " + id) } },
      keep: { gone, updated in
        #expect(gone == ["/gone"])
        for instance in gone { saved.adopt(instance, from: updated) }
      })
    #expect(moved.withLock { $0 } == ["/gone a/a.A", "/gone b/b.B"])
    #expect(saved.deleted(where: { _ in true }) == ["/kept"] && !cleanup.isRunning)
  }

  /// The three places where the disk can stall: finding what is gone, moving a
  /// launcher, and looking again before the result counts.
  @Test(arguments: ["finding", "moving", "confirming"])
  func aStalledDiskNeverHoldsUpTheQuit(_ place: String) async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    let hasMoved = Mutex(false)
    var saves = 0
    let start = SuspendingClock.now
    await cleanup.run(
      ledger(["a/A"]), within: .milliseconds(100),
      isDeleted: { path in
        let moved = hasMoved.withLock { $0 }
        if place == "finding" && !moved || place == "confirming" && moved { gate.pass() }
        return path == "/gone"
      },
      removeLauncher: { _, _ in
        if place == "moving" { gate.pass() }
        hasMoved.withLock { $0 = true }
      },
      keep: { _, _ in saves += 1 })
    #expect(SuspendingClock.now - start < .seconds(5))
    // Whoever removes the same files has to wait for the operation itself.
    #expect(gate.isReached && cleanup.isRunning)
    gate.open()
    try await waitUntil { !cleanup.isRunning }
    // The result came too late. Another copy may have cleared the claims by now.
    #expect(saves == 0)
  }

  @Test func anAttemptThatIsNotWantedMovesNothingMore() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    let moved = Mutex(0)
    var saves = 0
    let running = Task {
      await cleanup.run(
        ledger(), isDeleted: { $0 == "/gone" },
        removeLauncher: { _, _ in
          moved.withLock { $0 += 1 }
          gate.pass()
        }, keep: { _, _ in saves += 1 })
    }
    try await waitUntil { gate.isReached }
    // All data is about to be removed.
    cleanup.invalidate()
    gate.open()
    await running.value
    #expect(moved.withLock { $0 } == 1 && saves == 0)
  }

  @Test func quittingWaitsForTheAttemptFromTheStart() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    var saves = 0
    let first = Task {
      await cleanup.run(
        ledger(["a/A"]), isDeleted: { $0 == "/gone" }, removeLauncher: { _, _ in gate.pass() },
        keep: { _, _ in saves += 1 })
    }
    try await waitUntil { gate.isReached }
    let second = Task {
      await cleanup.run(
        ledger(["a/A"]), within: .seconds(20), isDeleted: { _ in true },
        removeLauncher: { _, _ in Issue.record("Only one attempt at a time") },
        keep: { _, _ in Issue.record("Only one attempt at a time") })
    }
    await Task.yield()
    gate.open()
    await first.value
    await second.value
    #expect(saves == 1 && !cleanup.isRunning)
  }

  @Test func nothingToDoEndsAtOnce() async {
    let cleanup = LauncherCleanup()
    var empty = LauncherLedger()
    empty.replaceAttached(["a/A"])
    #expect(!LauncherCleanup.mayBeNeeded(empty))
    await cleanup.run(
      empty, isDeleted: { _ in true }, removeLauncher: { _, _ in Issue.record("Moved") },
      keep: { _, _ in Issue.record("Saved") })
    #expect(!cleanup.isRunning)
  }
}
