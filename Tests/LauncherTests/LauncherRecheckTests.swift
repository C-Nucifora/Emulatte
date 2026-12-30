import AppLaunchers
import Foundation
import Testing
import TestSupport

@MainActor
@Suite("Launcher removal after a pause")
struct LauncherRecheckTests {
  private let id = UUID()
  private let start = SuspendingClock.now

  private func finish(_ timers: Task<Void, Never>?...) async throws {
    try await bounded {
      for timer in timers { await timer?.value }
    }
  }

  @Test func anHourOfMacSleepDoesNotConfirmAnUninstall() async throws {
    let check = LauncherRecheck(session: id, missing: ["notes"])
    let (ticks, clock) = AsyncStream.makeStream(of: SuspendingClock.Instant.self)
    let (waiting, signal) = AsyncStream.makeStream(of: Duration.self)
    defer { clock.finish() }
    func remaining() async throws -> Duration? {
      try await bounded {
        var iterator = waiting.makeAsyncIterator()
        return await iterator.next()
      }
    }
    var requests = 0
    let timer = check.resume(
      runningSession: { id }, now: start,
      sleep: { deadline in
        defer { signal.finish() }
        for await now in ticks {
          if now >= deadline { return }
          signal.yield(now.duration(to: deadline))
        }
        Issue.record("The timer still needed time after 15 waking seconds")
      },
      confirm: { _ in requests += 1 })
    let task = try #require(timer)

    func tick(elapsed: Duration, asleep: Duration = .zero) {
      clock.yield(start + (elapsed - asleep))
    }
    tick(elapsed: .seconds(5))
    #expect(try await remaining() == .seconds(10))
    tick(elapsed: .seconds(3605), asleep: .seconds(3600))
    #expect(try await remaining() == .seconds(10))
    #expect(requests == 0)
    tick(elapsed: .seconds(3615), asleep: .seconds(3600))
    clock.finish()
    try await finish(task)
    #expect(requests == 1)
  }

  @Test func removalNeedsTwoListsAndFifteenRunningSeconds() async throws {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes", "maps", "chess"], instance: "a")
    let first = ledger.record(["chess"], instance: "a")
    guard case .recheck(let absent) = first else {
      Issue.record("Missing apps need a second list")
      return
    }
    let check = LauncherRecheck(session: id, missing: absent)
    let old = check.resume(
      runningSession: { id }, now: start,
      sleep: { deadline in #expect(deadline == start + .seconds(15)) },
      confirm: { _ in Issue.record("The cancelled timer asked Android for a list") })
    check.pause(at: start + .seconds(10))
    let resume = start + .seconds(500)
    var removed: [String] = []
    let current = check.resume(
      runningSession: { id }, now: resume,
      sleep: { deadline in #expect(deadline == resume + .seconds(5)) },
      confirm: { missing in
        // Notes returned during an update. Chess is absent for the first time.
        let second = ledger.record(["notes"], instance: "a", confirming: missing)
        guard case .remove(let apps, let instance) = second else {
          Issue.record("Maps should be gone")
          return
        }
        ledger.forget(apps, instance: instance) { removed.append($0) }
      })
    try await finish(old, current)
    #expect(removed == ["maps"])
    #expect(ledger.update([], instance: "a") == ["notes", "chess"])
    #expect(
      check.resume(runningSession: { id }, confirm: { _ in Issue.record("Polled again") }) == nil)
  }

  @Test func recheckRemovesOnlyTheExactActivityStillMissing() async throws {
    var ledger = LauncherLedger()
    let listed = ["K", ".\u{212A}"].map { LauncherComponent(package: "notes", activity: $0) }
    _ = ledger.record(Set(listed.map(LauncherLedger.ID.init)), instance: "a")
    guard case .recheck(let absent) = ledger.record([], instance: "a") else {
      Issue.record("Expected both activities to be checked")
      return
    }
    let check = LauncherRecheck(session: id, missing: absent)
    var removed: [String] = []
    let timer = check.resume(
      runningSession: { id }, sleep: { _ in },
      confirm: { missing in
        #expect(missing.count == 2)
        let step = ledger.record(["notes/notes.K"], instance: "a", confirming: missing)
        guard case .remove(let gone, let instance) = step else {
          Issue.record("Only the Kelvin sign activity is still missing")
          return
        }
        ledger.forget(gone, instance: instance) { removed.append($0) }
      })
    try await finish(timer)
    #expect(removed.map { Array($0.utf8) } == [Array("notes/notes.\u{212A}".utf8)])
    #expect(ledger.record(["notes/K"], instance: "a") == .done)
  }

  @Test(arguments: [false, true])
  func aQueuedWakeupCannotQueryAPausedOrSwitchedGuest(switched: Bool) async throws {
    let check = LauncherRecheck(session: id, missing: ["notes"])
    var running: UUID? = id
    var commands = 0
    let timer = check.resume(
      runningSession: { running },
      sleep: { _ in
        running = switched ? UUID() : nil
      }, confirm: { _ in commands += 1 })
    try await finish(timer)
    #expect(commands == 0)
    #expect(!check.confirming)
    #expect(check.resume(runningSession: { running }, confirm: { _ in commands += 1 }) == nil)
  }

  @Test func replacingAListCancelsItsTimer() async throws {
    var check: LauncherRecheck? = LauncherRecheck(session: id, missing: ["notes"])
    let timer = check?.resume(
      runningSession: { id }, sleep: { _ in },
      confirm: { _ in
        Issue.record("A superseded list cannot confirm removal")
      })
    check = nil
    try await finish(timer)
    #expect(timer?.isCancelled == true)
  }

  @Test(arguments: [false, true])
  func aCancelledTimerCanBeStartedAgain(sleepThrows: Bool) async throws {
    let check = LauncherRecheck(session: id, missing: ["notes"])
    var requests = 0
    let first = check.resume(
      runningSession: { id },
      sleep: { _ in if sleepThrows { try Task.checkCancellation() } },
      confirm: { _ in requests += 1 })
    first?.cancel()
    try await finish(first)
    #expect(requests == 0)
    let retry = check.resume(
      runningSession: { id }, sleep: { _ in }, confirm: { _ in requests += 1 })
    try await finish(retry)
    #expect(requests == 1)
  }

  @Test func repeatedPausesPreserveTheRemainingDelay() async throws {
    let check = LauncherRecheck(session: id, missing: ["notes"])
    var requests = 0
    let first = check.resume(
      runningSession: { id }, now: start, sleep: { _ in }, confirm: { _ in requests += 1 })
    check.pause(at: start + .seconds(6))
    check.pause(at: start + .seconds(20))
    let second = check.resume(
      runningSession: { id }, now: start + .seconds(30), sleep: { _ in },
      confirm: { _ in requests += 1 })
    check.pause(at: start + .seconds(34))
    let last = check.resume(
      runningSession: { id }, now: start + .seconds(100),
      sleep: { deadline in #expect(deadline == start + .seconds(105)) },
      confirm: { _ in requests += 1 })
    try await finish(first, second, last)
    #expect(requests == 1)
  }

  @Test func anInterruptedRequestIsDueOnResume() async throws {
    let check = LauncherRecheck(session: id, missing: ["maps"])
    var requests: [LauncherLedger.IDs] = []
    let first = check.resume(runningSession: { id }, sleep: { _ in }, confirm: { requests.append($0) })
    try await finish(first)
    #expect(check.confirming)
    check.pause()
    let resume = start + .seconds(60)
    let resumed = check.resume(
      runningSession: { id }, now: resume, sleep: { deadline in #expect(deadline == resume) },
      confirm: { requests.append($0) })
    try await finish(resumed)
    #expect(requests == [["maps"], ["maps"]])
  }

  @Test func aPauseAfterTheSecondListRequiresANewListBeforeRemoval() async throws {
    var ledger = LauncherLedger()
    _ = ledger.update(["maps", "notes", "chess"], instance: "a")
    let first = ledger.record([], instance: "a")
    guard case .recheck(let missing) = first else {
      Issue.record("Expected a second list")
      return
    }
    let second = ledger.record(["chess"], instance: "a", confirming: missing)
    guard case .remove(let pending, let instance) = second else {
      Issue.record("Expected removal to be queued")
      return
    }
    var removed: [String] = []
    let work = LatestTask()
    let queued = work.run {
      guard !Task.isCancelled else { return }
      ledger.forget(pending, instance: instance) { removed.append($0) }
    }
    // Pause before the queued removal runs. Maps returns before Android resumes.
    let check = LauncherRecheck.interruptRemoval(queued, session: id, missing: pending)
    #expect(check.resume(runningSession: { nil }, confirm: { _ in Issue.record("Paused") }) == nil)
    var requests = 0
    let refresh = check.resume(
      runningSession: { id }, now: start, sleep: { deadline in #expect(deadline == start) },
      confirm: { candidates in
        requests += 1
        #expect(removed.isEmpty)
        let fresh = ledger.record(["maps"], instance: "a", confirming: candidates)
        guard case .remove(let absent, let owner) = fresh else {
          Issue.record("Notes should still be missing")
          return
        }
        ledger.forget(absent, instance: owner) { removed.append($0) }
      })
    try await finish(queued, refresh)
    #expect(requests == 1)
    #expect(removed == ["notes"])
    #expect(ledger.update([], instance: "a") == ["maps", "chess"])
  }
}
