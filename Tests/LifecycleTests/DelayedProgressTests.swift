import Lifecycle
import Testing

@Suite("Progress that doesn't flash", .timeLimit(.minutes(1)))
@MainActor
struct DelayedProgressTests {
  @MainActor private final class Sheet {
    var events: [String] = []
    var shownAt: SuspendingClock.Instant?
    var time = Duration.zero
    var isDismissed = false

    func show() {
      events.append("show")
      shownAt = .now
    }
    func hide() {
      events.append("hide")
      if let shownAt { time = .now - shownAt }
    }
  }

  @Test func theLimitsOfTheInterface() {
    #expect(DelayedProgress.delay == .milliseconds(300) && DelayedProgress.minimum == .seconds(1))
  }

  @Test func quickWorkShowsNothing() async throws {
    let sheet = Sheet()
    let value = try await DelayedProgress.run(
      delay: .seconds(30), { 7 }, show: { sheet.show() }, hide: { sheet.hide() })
    #expect(value == 7 && sheet.events.isEmpty)
  }

  /// A disk that answers just after the progress appeared.
  @Test func whatAppearsStaysLongEnough() async throws {
    let sheet = Sheet()
    try await DelayedProgress.run(
      delay: .milliseconds(20), minimum: .milliseconds(200),
      { while sheet.events.isEmpty { try await Task.sleep(for: .milliseconds(1)) } },
      show: { sheet.show() }, hide: { sheet.hide() })
    #expect(sheet.events == ["show", "hide"] && sheet.time >= .milliseconds(190))
  }

  @Test func aFailureStillHidesIt() async {
    struct Failed: Error {}
    let sheet = Sheet()
    var failed = false
    do {
      try await DelayedProgress.run(
        delay: .milliseconds(1), minimum: .milliseconds(1),
        {
          while sheet.events.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
          throw Failed()
        }, show: { sheet.show() }, hide: { sheet.hide() })
    } catch { failed = error is Failed }
    #expect(failed)
    #expect(sheet.events == ["show", "hide"])
  }

  @Test func cancellingEndsItAtOnce() async throws {
    let sheet = Sheet()
    let start = SuspendingClock.now
    try await DelayedProgress.run(
      delay: .milliseconds(1), minimum: .seconds(30),
      {
        while sheet.events.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        // Closed while it only stays on for reading.
        Task {
          try? await Task.sleep(for: .milliseconds(20))
          sheet.isDismissed = true
        }
      }, show: { sheet.show() }, isDismissed: { sheet.isDismissed }, hide: { sheet.hide() })
    #expect(sheet.events == ["show"] && SuspendingClock.now - start < .seconds(10))
  }

  /// The reviewer's case: the scan fails, and Cancel comes while the progress
  /// only stays on for reading.
  @Test func cancellingHidesAFailure() async throws {
    struct Failed: Error {}
    let sheet = Sheet()
    let value: Int? = try await DelayedProgress.run(
      delay: .milliseconds(1), minimum: .seconds(30),
      {
        while sheet.events.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        Task {
          try? await Task.sleep(for: .milliseconds(20))
          sheet.isDismissed = true
        }
        throw Failed()
      }, show: { sheet.show() }, isDismissed: { sheet.isDismissed }, hide: { sheet.hide() })
    #expect(value == nil && sheet.events == ["show"])
  }

  /// The system can take its time to show it, also longer than the work takes.
  @Test func theMinimumStartsOnTheScreen() async throws {
    let sheet = Sheet()
    var isRequested = false
    let value = try await DelayedProgress.run(
      delay: .milliseconds(1), minimum: .milliseconds(200),
      {
        while !isRequested { try await Task.sleep(for: .milliseconds(1)) }
        return 7
      },
      show: {
        isRequested = true
        try? await Task.sleep(for: .milliseconds(300))
        sheet.show()
      }, hide: { sheet.hide() })
    #expect(value == 7 && sheet.events == ["show", "hide"] && sheet.time >= .milliseconds(190))
  }

  @Test func nothingWaitsBehindAnotherSheet() async throws {
    let sheet = Sheet()
    var asked = 0
    var isFree = false
    func canShow() -> Bool {
      asked += 1
      return isFree
    }
    // The work ends while something else is in the way.
    try await DelayedProgress.run(
      delay: .milliseconds(1),
      { while asked < 3 { try await Task.sleep(for: .milliseconds(1)) } },
      canShow: { canShow() }, show: { sheet.show() }, hide: { sheet.hide() })
    isFree = true
    try await Task.sleep(for: .milliseconds(50))
    #expect(sheet.events.isEmpty)
    // It goes away while the work still runs.
    isFree = false
    asked = 0
    try await DelayedProgress.run(
      delay: .milliseconds(1), minimum: .milliseconds(1),
      {
        while asked < 3 { try await Task.sleep(for: .milliseconds(1)) }
        isFree = true
        while sheet.events.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
      }, canShow: { canShow() }, show: { sheet.show() }, hide: { sheet.hide() })
    #expect(sheet.events == ["show", "hide"])
  }
}
