import Dispatch
import Foundation
import Synchronization
import Testing
import TestSupport

@testable import AppLaunchers

/// Stand-ins for a disk that stalls. The app gives the clean-up five seconds. Here
/// the time is up when a test says so, after a signal that the work got where the
/// test wants it.
@Suite("Launcher clean-up with a deadline", .timeLimit(.minutes(1)))
@MainActor
struct LauncherCleanupTests {
  /// Blocks a background thread until the test opens it.
  private final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let reached = Mutex(false)
    var isReached: Bool { reached.withLock { $0 } }

    /// Marks the main queue. `Thread.isMainThread` can't tell here, because
    /// another thread may be the one that runs that queue.
    private static let mainQueue: DispatchSpecificKey<Bool> = {
      let key = DispatchSpecificKey<Bool>()
      DispatchQueue.main.setSpecific(key: key, value: true)
      return key
    }()

    func pass() {
      reached.withLock { $0 = true }
      // The disk belongs off the main queue. Blocking that one would also stop
      // the test from ever opening the gate.
      if DispatchQueue.getSpecific(key: Self.mainQueue) != nil {
        Issue.record("The disk was read on the main queue.")
        return
      }
      semaphore.wait()
      semaphore.signal()
    }
    func open() { semaphore.signal() }
  }

  /// Time that is up when the test says so.
  private final class Limit: Sendable {
    private let isOver = Mutex(false)

    var deadline: LauncherCleanup.Deadline {
      let isOver: @Sendable () -> Bool = { self.isOver.withLock { $0 } }
      return .init(
        isOver: isOver,
        wait: { while !isOver() { try await Task.sleep(for: .milliseconds(1)) } })
    }
    func pass() { isOver.withLock { $0 = true } }
  }

  /// Starts something and returns once it has got as far as it can without waiting.
  /// It runs on the main actor too, so nothing sees the flag before that.
  private func started(_ body: @escaping @MainActor () async -> Void) async throws -> Task<Void, Never> {
    var hasBegun = false
    let task = Task {
      hasBegun = true
      await body()
    }
    try await waitUntil { hasBegun }
    return task
  }

  private func ledger(_ apps: LauncherLedger.IDs = ["a/A", "b/B"]) -> LauncherLedger {
    var ledger = LauncherLedger()
    _ = ledger.update(apps, instance: "/gone")
    _ = ledger.update(["c/C"], instance: "/kept")
    return ledger
  }

  private struct WaitFailed: Error {}

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(45)
    while !condition() {
      guard ContinuousClock.now < deadline else { throw WaitFailed() }
      try await Task.sleep(for: .milliseconds(1))
    }
  }

  /// The app's side: a saved ledger that lists from Android also change.
  @MainActor
  private final class Saved {
    var ledger: LauncherLedger
    var saves = 0
    init(_ ledger: LauncherLedger) { self.ledger = ledger }

    func keep(_ gone: [String], _ updated: LauncherLedger, _ snapshot: LauncherLedger) {
      saves += 1
      for instance in gone { ledger.adopt(instance, from: updated, since: snapshot) }
    }
  }

  @Test(arguments: [true, false])
  func anOwnershipScanAbandonsAStalledRead(quitting: Bool) async throws {
    let scan = LauncherOwnershipScan()
    let limit = Limit()
    let gate = Gate()
    defer { gate.open() }
    let finished = Mutex(false)
    let reads = Mutex(0)
    let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["A", "B"] {
      try FileManager.default.createDirectory(
        at: root.appending(path: "key/" + name + ".app"), withIntermediateDirectories: true)
    }
    let result = Task {
      await scan.run(until: limit.deadline) { wanted in
        defer { finished.withLock { $0 = true } }
        return InstalledLaunchers.confirmsAbsence(of: .attached, in: root, isWanted: wanted) { _ in
          reads.withLock { $0 += 1 }
          gate.pass()
          return .init(owner: .instance(UUID()), package: "a", activity: "A", isNamed: false)
        }
      }
    }
    try await waitUntil { gate.isReached }
    if quitting { scan.abandon() } else { limit.pass() }
    let absent = try await bounded { await result.value }
    #expect(!absent && !finished.withLock { $0 })
    gate.open()
    try await waitUntil { finished.withLock { $0 } }
    #expect(reads.withLock { $0 } == 1)
    let found = try await bounded { @MainActor in
      await scan.run(until: Limit().deadline) { wanted in wanted() }
    }
    #expect(found)
  }

  @Test func aCleanUpSavesOnlyWhatIsGone() async throws {
    let cleanup = LauncherCleanup()
    let saved = Saved(ledger())
    let moved = Mutex<Set<String>>([])
    try await bounded { @MainActor in
      await cleanup.run(
        until: Limit().deadline, latest: { saved.ledger },
        .init(
          isDeleted: { $0 == "/gone" },
          remove: { instance, id, _ in moved.withLock { _ = $0.insert(instance + " " + id) } },
          keep: { gone, updated, snapshot in
            #expect(gone == ["/gone"])
            saved.keep(gone, updated, snapshot)
          }))
    }
    #expect(moved.withLock { $0 } == ["/gone a/a.A", "/gone b/b.B"])
    #expect(saved.ledger.deleted(where: { _ in true }) == ["/kept"] && !cleanup.isRunning)
  }

  /// The places where the disk can stall: finding what is gone, looking again right
  /// before a move, the move, and looking again before the result counts.
  @Test(arguments: ["finding", "checking", "moving", "confirming"])
  func aStalledDiskNeverHoldsUpTheQuit(_ place: String) async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    let hasMoved = Mutex(false)
    let looks = Mutex(0)
    let saved = Saved(ledger(["a/A"]))
    let limit = Limit()
    let quit = try await started {
      await cleanup.run(until: limit.deadline, latest: { saved.ledger }, .init(
        isDeleted: { path in
          let moved = hasMoved.withLock { $0 }
          let look = looks.withLock { looks in
            if path == "/gone" { looks += 1 }
            return looks
          }
          if place == "checking" && path == "/gone" && look == 2 { gate.pass() }
          if place == "finding" && !moved || place == "confirming" && moved { gate.pass() }
          return path == "/gone"
        },
        remove: { _, _, _ in
          if place == "moving" { gate.pass() }
          hasMoved.withLock { $0 = true }
        }, keep: saved.keep))
    }
    // The disk stalls in the place that this case is about, and stays that way.
    try await waitUntil { gate.isReached }
    limit.pass()
    try await bounded { await quit.value }
    // Whoever removes the same files has to wait for the operation itself.
    #expect(cleanup.isRunning)
    gate.open()
    try await waitUntil { !cleanup.isRunning }
    // The result came too late. Another copy may have cleared the claims by now.
    #expect(saved.saves == 0)
    // A look that ends after the deadline is not followed by a move.
    #expect(hasMoved.withLock { $0 } == ["moving", "confirming"].contains(place))
  }

  /// The last look before each move is the app's own, inside `remove`.
  @Test func anExpiredAttemptBeginsNoOtherMove() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    let moved = Mutex(0)
    let saved = Saved(ledger())
    let limit = Limit()
    let quit = try await started {
      await cleanup.run(until: limit.deadline, latest: { saved.ledger }, .init(
        isDeleted: { $0 == "/gone" },
        remove: { _, _, isWanted in
          // Two bundles of one launcher, each with a look at the disk before it.
          for _ in 0..<2 {
            gate.pass()
            guard isWanted() else { throw CancellationError() }
            moved.withLock { $0 += 1 }
          }
        }, keep: saved.keep))
    }
    try await waitUntil { gate.isReached }
    limit.pass()
    try await bounded { await quit.value }
    gate.open()
    try await waitUntil { !cleanup.isRunning }
    #expect(moved.withLock { $0 } == 0 && saved.saves == 0)
  }

  /// The reviewer's case: the first instance is restored and lists another app
  /// while the look at the second one stalls.
  @Test func aRestoredInstanceKeepsItsNewClaims() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    var start = LauncherLedger()
    _ = start.update(["a/A"], instance: "/first")
    _ = start.update(["b/B"], instance: "/second")
    let saved = Saved(start)
    let looks = Mutex(0)
    let running = Task {
      await cleanup.run(
        latest: { saved.ledger },
        .init(
          isDeleted: { path in
            // Both are looked at before and after their move. Stall the last look.
            if path == "/second", looks.withLock({ $0 += 1; return $0 }) == 3 { gate.pass() }
            return true
          }, remove: { _, _, _ in }, keep: saved.keep))
    }
    try await waitUntil { gate.isReached }
    _ = saved.ledger.update(["a/A", "new/N"], instance: "/first")
    let restored = saved.ledger
    gate.open()
    try await bounded { await running.value }
    #expect(saved.saves == 1)
    var expected = restored
    expected.adopt("/second", from: LauncherLedger(), since: restored)
    #expect(saved.ledger == expected)
  }

  @Test func allDataCanGoOnceAnAttemptHasStopped() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    let moved = Mutex(0)
    let saved = Saved(ledger())
    let running = Task {
      await cleanup.run(
        latest: { saved.ledger },
        .init(
          isDeleted: { $0 == "/gone" },
          remove: { _, _, _ in
            moved.withLock { $0 += 1 }
            gate.pass()
          }, keep: saved.keep))
    }
    try await waitUntil { gate.isReached }
    let stopping = try await started { await cleanup.stop() }
    #expect(cleanup.isRunning)
    gate.open()
    try await bounded { await stopping.value }
    #expect(!cleanup.isRunning)
    try await bounded { await running.value }
    #expect(moved.withLock { $0 } == 1 && saved.saves == 0)
    try await bounded { await cleanup.stop() }
  }

  /// Each look can stall, so none follows a stop.
  @Test func nothingIsLookedAtAfterAStop() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    let looks = Mutex(0)
    let saved = Saved(ledger())
    let running = Task {
      await cleanup.run(
        latest: { saved.ledger },
        .init(
          isDeleted: { _ in
            looks.withLock { $0 += 1 }
            gate.pass()
            return true
          }, remove: { _, _, _ in Issue.record("Moved after the stop") }, keep: saved.keep))
    }
    try await waitUntil { gate.isReached }
    let stopping = try await started { await cleanup.stop() }
    gate.open()
    try await bounded { await stopping.value }
    try await bounded { await running.value }
    #expect(looks.withLock { $0 } == 1 && saved.saves == 0)
  }

  /// The attempt from the start is busy when another instance goes and the person
  /// quits. That instance needs an attempt of its own, in the same time.
  @Test func quittingAlsoTakesWhatWentMeanwhile() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    let saved = Saved(ledger(["a/A"]))
    let gone = Mutex<Set<String>>(["/gone"])
    let moved = Mutex<[String]>([])
    let work = LauncherCleanup.Work(
      isDeleted: { path in gone.withLock { $0.contains(path) } },
      remove: { instance, _, _ in
        gate.pass()
        moved.withLock { $0.append(instance) }
      }, keep: saved.keep)
    let first = Task { await cleanup.run(latest: { saved.ledger }, work) }
    try await waitUntil { gate.isReached }
    gone.withLock { _ = $0.insert("/kept") }
    let quit = try await started {
      await cleanup.run(until: Limit().deadline, latest: { saved.ledger }, work)
    }
    gate.open()
    try await bounded { await first.value }
    try await bounded { await quit.value }
    #expect(moved.withLock { $0 } == ["/gone", "/kept"])
    #expect(!LauncherCleanup.mayBeNeeded(saved.ledger) && !cleanup.isRunning)
  }

  @Test func bothAttemptsShareOneDeadline() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    let saved = Saved(ledger(["a/A"]))
    let work = LauncherCleanup.Work(
      isDeleted: { $0 == "/gone" }, remove: { _, _, _ in gate.pass() }, keep: saved.keep)
    let first = Task { await cleanup.run(latest: { saved.ledger }, work) }
    try await waitUntil { gate.isReached }
    // This one goes by the real clock. The gate holds the first attempt past it.
    try await bounded { @MainActor in
      await cleanup.run(within: .milliseconds(20), latest: { saved.ledger }, work)
    }
    #expect(cleanup.isRunning)
    gate.open()
    try await bounded { await first.value }
    #expect(saved.saves == 0)
  }

  @Test func nothingToDoEndsAtOnce() async throws {
    let cleanup = LauncherCleanup()
    var empty = LauncherLedger()
    empty.replaceAttached(["a/A"])
    #expect(!LauncherCleanup.mayBeNeeded(empty))
    try await bounded { @MainActor in
      await cleanup.run(
        latest: { empty },
        .init(
          isDeleted: { _ in true }, remove: { _, _, _ in Issue.record("Moved") },
          keep: { _, _, _ in Issue.record("Saved") }))
    }
    #expect(!cleanup.isRunning)
  }

  @Test func aRebuiltLedgerRetriesOnlyListedOwners() async throws {
    var rebuilt = LauncherLedger(rebuilding: true)
    _ = rebuilt.record(["a/A"], instance: "/gone")
    _ = rebuilt.record(["c/C"], instance: "/kept")
    var moved: [String] = []
    let left = rebuilt.retryCleanup(where: { $0 != "/kept" }) { owner, app in
      moved.append(owner + " " + app)
    }
    #expect(left == ["/gone"])
    #expect(moved == ["/gone a/a.A"])
    #expect(rebuilt.deleted { _ in true } == ["/kept"])
    #expect(!rebuilt.canCleanUp("/unknown"))
  }

  @Test func anAttemptUpdatesOnlyMatchingClaimsAfterDamage() async throws {
    let cleanup = LauncherCleanup()
    let gate = Gate()
    defer { gate.open() }
    var original = ledger(["a/A"])
    _ = original.record(["b/B"], instance: "/unknown")
    let saved = Saved(original)
    let running = Task {
      await cleanup.run(
        latest: { saved.ledger },
        .init(isDeleted: { _ in true }, remove: { _, _, _ in gate.pass() }, keep: saved.keep))
    }
    try await waitUntil { gate.isReached }
    var rebuilt = LauncherLedger(rebuilding: true)
    _ = rebuilt.record(["a/A"], instance: "/gone")
    _ = rebuilt.record(["c/C", "d/D"], instance: "/kept")
    saved.ledger = rebuilt
    gate.open()
    try await bounded { await running.value }
    var expected = LauncherLedger(rebuilding: true)
    _ = expected.record(["c/C", "d/D"], instance: "/kept")
    #expect(saved.saves == 1 && saved.ledger == expected)
    #expect(!saved.ledger.canCleanUp("/unknown"))
  }
}
