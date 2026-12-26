import AppLaunchers
import Testing
import TestSupport

@Suite("Launcher work around a removal", .timeLimit(.minutes(1)))
@MainActor
struct LauncherUpkeepTests {
  /// One run of the work, which goes on until the test lets it end.
  @MainActor private final class Work {
    var runs = 0
    var isHeld = true
    var active = 0
    var overlapped = false
    var finished = 0

    func run(_ permit: LauncherUpkeep.Permit) async {
      runs += 1
      active += 1
      if active > 1 { overlapped = true }
      while isHeld { try? await Task.sleep(for: .milliseconds(1)) }
      active -= 1
      if permit.isValid { finished += 1 }
    }
    func waitForStart() async throws {
      try await bounded { @MainActor in
        while self.runs == 0 { try await Task.sleep(for: .milliseconds(1)) }
      }
    }
  }

  @Test func theWorkIsDoneOnce() async throws {
    let work = Work()
    work.isHeld = false
    let upkeep = LauncherUpkeep { await work.run($0) }
    upkeep.begin()
    upkeep.begin()
    #expect(upkeep.isRunning)
    try await bounded { await upkeep.waitUntilStopped() }
    upkeep.begin()
    #expect(work.runs == 1 && work.finished == 1 && !upkeep.isRunning)
  }

  /// The reviewer's case: a stop is asked for, the person cancels, and only then
  /// does the work stop. It has to run again.
  @Test func cancellingARemovalStartsTheWorkAgain() async throws {
    let work = Work()
    let upkeep = LauncherUpkeep { await work.run($0) }
    upkeep.begin()
    defer { work.isHeld = false }
    try await work.waitForStart()
    upkeep.pause()
    let waiting = Task { await upkeep.waitUntilStopped() }
    upkeep.resume()
    // The app asks again as well, which must not add a run.
    upkeep.begin()
    #expect(work.runs == 1)
    work.isHeld = false
    try await bounded { await waiting.value }
    try await bounded { await upkeep.waitUntilStopped() }
    #expect(work.runs == 2 && work.finished == 1 && !work.overlapped)
  }

  @Test func aNewerRemovalKeepsTheWorkStopped() async throws {
    let work = Work()
    let upkeep = LauncherUpkeep { await work.run($0) }
    upkeep.begin()
    defer { work.isHeld = false }
    try await work.waitForStart()
    upkeep.pause()
    let first = Task { await upkeep.waitUntilStopped() }
    // The first is cancelled and the person chooses it again at once.
    upkeep.resume()
    upkeep.pause()
    work.isHeld = false
    try await bounded { await upkeep.waitUntilStopped() }
    try await bounded { await first.value }
    #expect(work.runs == 1 && !upkeep.isRunning)
    // The second doesn't happen either.
    upkeep.resume()
    try await bounded { await upkeep.waitUntilStopped() }
    #expect(work.runs == 2 && work.finished == 1)
  }

  @Test func nothingStartsDuringARemoval() async throws {
    let work = Work()
    work.isHeld = false
    let upkeep = LauncherUpkeep { await work.run($0) }
    upkeep.pause()
    upkeep.begin()
    #expect(!upkeep.isRunning)
    upkeep.resume()
    try await bounded { await upkeep.waitUntilStopped() }
    #expect(work.runs == 1)
    // Work that is stopped before its first step takes none.
    let stopped = Work()
    let early = LauncherUpkeep { await stopped.run($0) }
    early.begin()
    early.pause()
    try await bounded { await early.waitUntilStopped() }
    #expect(stopped.runs == 0)
    // Without anything due, a removal that is cancelled starts nothing.
    let idle = LauncherUpkeep { _ in Issue.record("Nobody asked for this") }
    idle.pause()
    idle.resume()
    #expect(!idle.isRunning)
  }
}
