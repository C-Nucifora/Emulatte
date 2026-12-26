import Synchronization
import Testing
import TestSupport

@testable import Lifecycle

@Suite("Progress that doesn't flash", .timeLimit(.minutes(1)))
@MainActor
struct DelayedProgressTests {
  private struct Failed: Error {}

  @MainActor private final class Sheet {
    var events: [String] = []
    var shownAt: SuspendingClock.Instant?
    var time = Duration.zero

    func show() {
      events.append("show")
      shownAt = .now
    }
    func hide() {
      events.append("hide")
      if let shownAt { time = .now - shownAt }
    }
  }

  /// Work that goes on until the test lets it end.
  private final class Work: Sendable {
    private let isHeld = Mutex(true)
    func finish() { isHeld.withLock { $0 = false } }
    func wait() async throws {
      while isHeld.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
    }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(1)) }
  }

  @Test func theLimitsOfTheInterface() {
    #expect(DelayedProgress.delay == .milliseconds(300) && DelayedProgress.minimum == .seconds(1))
  }

  @Test func quickWorkShowsNothing() async throws {
    let sheet = Sheet()
    let delay = HeldDelay()
    defer { delay.wake() }
    let running = DelayedProgress.$pause.withValue(delay.pass) {
      Task {
        try await DelayedProgress.run(
          { 7 },
          canShow: {
            Issue.record("The work had ended")
            return false
          }, show: { sheet.show() }, hide: { sheet.hide() })
      }
    }
    defer { running.cancel() }
    // The end of the work has to end the delay, because nothing else does.
    #expect(try await outcome(of: running, release: delay.wake) == 7)
    #expect(sheet.events.isEmpty)
  }

  /// A disk that answers just after the progress appeared.
  @Test func whatAppearsStaysLongEnough() async throws {
    let sheet = Sheet()
    let work = Work()
    try await DelayedProgress.run(
      delay: .milliseconds(1), minimum: .milliseconds(200), { try await work.wait() },
      show: {
        sheet.show()
        work.finish()
      }, hide: { sheet.hide() })
    #expect(sheet.events == ["show", "hide"] && sheet.time >= .milliseconds(200))
  }

  /// The system can take its time to show it, also longer than the work takes.
  @Test func theMinimumStartsOnTheScreen() async throws {
    let sheet = Sheet()
    let work = Work()
    let value = try await DelayedProgress.run(
      delay: .milliseconds(1), minimum: .milliseconds(200),
      {
        try await work.wait()
        return 7
      },
      show: {
        work.finish()
        try? await Task.sleep(for: .milliseconds(300))
        sheet.show()
      }, hide: { sheet.hide() })
    #expect(value == 7 && sheet.events == ["show", "hide"] && sheet.time >= .milliseconds(200))
  }

  @Test func aFailureStillHidesIt() async throws {
    let sheet = Sheet()
    let work = Work()
    var failed = false
    do {
      try await DelayedProgress.run(
        delay: .milliseconds(1), minimum: .milliseconds(1),
        {
          try await work.wait()
          throw Failed()
        },
        show: {
          sheet.show()
          work.finish()
        }, hide: { sheet.hide() })
    } catch { failed = error is Failed }
    #expect(failed && sheet.events == ["show", "hide"])
  }

  /// Also if the work ended or failed while the progress only stays on for reading.
  @Test(arguments: [false, true])
  func cancellingWinsOverWhateverTheWorkDid(fails: Bool) async throws {
    let sheet = Sheet()
    let work = Work()
    let control = DelayedProgress.Control()
    let ended = Mutex(false)
    let running = Task {
      try await DelayedProgress.run(
        delay: .milliseconds(1), minimum: .seconds(1000), until: control,
        {
          try await work.wait()
          ended.withLock { $0 = true }
          if fails { throw Failed() }
        }, show: { sheet.show() }, hide: { sheet.hide() })
    }
    defer {
      running.cancel()
      work.finish()
    }
    try await waitUntil { sheet.events == ["show"] }
    work.finish()
    try await waitUntil { ended.withLock { $0 } }
    control.end(.cancelled)
    #expect(try await outcome(of: running, release: work.finish) == nil)
    // It closed itself.
    #expect(sheet.events == ["show"])
  }

  /// Nobody could cancel the work behind another sheet, so it ends there. This work
  /// never ends by itself, so nothing else can end the wait.
  @Test func anotherSheetEndsTheWork() async throws {
    let sheet = Sheet()
    let work = Work()
    let control = DelayedProgress.Control()
    let ended = Mutex(false)
    var asked = 0
    let running = Task {
      try await DelayedProgress.run(
        delay: .milliseconds(1), until: control,
        {
          defer { ended.withLock { $0 = true } }
          try await work.wait()
        },
        canShow: {
          asked += 1
          return false
        }, show: { sheet.show() }, hide: { sheet.hide() })
    }
    defer {
      running.cancel()
      work.finish()
    }
    #expect(try await outcome(of: running, release: work.finish) == nil)
    #expect(control.reason == .blocked && asked == 1 && sheet.events.isEmpty)
    // Nobody waits for the work, but it hears that it can stop.
    try await waitUntil { ended.withLock { $0 } }
  }

  /// The reviewer's case: the result is there, but not picked up yet, when another
  /// sheet turns out to be in the way. Whichever comes first, both must agree.
  @Test func aResultNeverBeatsTheOtherSheet() async throws {
    for round in 0..<2000 {
      let control = DelayedProgress.Control()
      var asked = false
      var value: Int?
      var failed = false
      do {
        value = try await DelayedProgress.run(
          delay: .zero, until: control,
          {
            if round % 2 == 0 { throw Failed() }
            return 7
          },
          canShow: {
            asked = true
            return false
          }, show: {}, hide: {})
      } catch { failed = true }
      #expect((control.reason == .blocked) == asked)
      #expect(asked ? value == nil && !failed : failed || value == 7)
    }
  }

  /// The same with the order fixed: the work has ended, and then comes the reason.
  @Test func aReasonThatComesWithTheResultCounts() async throws {
    let control = DelayedProgress.Control()
    let delay = HeldDelay()
    defer { delay.wake() }
    let running = DelayedProgress.$pause.withValue(delay.pass) {
      Task {
        try await DelayedProgress.run(
          until: control,
          {
            await control.end(.blocked)
            return 7
          }, show: {}, hide: {})
      }
    }
    defer { running.cancel() }
    #expect(try await outcome(of: running, release: delay.wake) == nil)
    // It is for the whole removal, so the next step doesn't begin.
    let next = try await DelayedProgress.run(
      until: control, { Issue.record("The next step began") }, show: {}, hide: {})
    #expect(next == nil)
  }

  /// The work may be stuck for good, before or after the progress has appeared.
  @Test(arguments: [false, true])
  func closingTheWindowEndsWorkThatIsStuck(isShown: Bool) async throws {
    let sheet = Sheet()
    let control = DelayedProgress.Control()
    let delay = HeldDelay()
    if isShown { delay.wake() }
    defer { delay.wake() }
    let hasBegun = Mutex(false)
    // Like a disk, it doesn't hear that it was cancelled.
    let stuck = Mutex<CheckedContinuation<Void, Never>?>(nil)
    defer { stuck.withLock { $0 }?.resume() }
    let running = DelayedProgress.$pause.withValue(delay.pass) {
      Task {
        try await DelayedProgress.run(
          minimum: .seconds(1000), until: control,
          {
            await withCheckedContinuation { continuation in // test-wait-ok This is the stuck work. Its waiter is bounded.
              stuck.withLock { $0 = continuation }
              hasBegun.withLock { $0 = true }
            }
          }, show: { sheet.show() }, hide: { sheet.hide() })
      }
    }
    defer { running.cancel() }
    try await waitUntil { hasBegun.withLock { $0 } && !sheet.events.isEmpty == isShown }
    control.end(.closed)
    // Nothing can cancel the stuck work, so only a limit of its own ends a wait that closing didn't.
    #expect(try await bounded { try await outcome(of: running, release: delay.wake) } == nil)
    // The sheet must not be there when the window opens again.
    #expect(sheet.events == (isShown ? ["show", "hide"] : []))
  }

  @Test func theFirstReasonStays() {
    let control = DelayedProgress.Control()
    control.end(.blocked)
    control.end(.closed)
    #expect(control.reason == .blocked)
  }
}
