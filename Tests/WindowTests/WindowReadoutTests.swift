import Testing

@testable import PlayerWindows

@Suite("The line under a window's title")
struct WindowReadoutTests {
  @Test(arguments: [false, true], [false, true])
  func theMeterAndTimerStopWhenCoveredOrPaused(showsRates: Bool, recording: Bool) {
    let running = ReadoutSchedule(
      visible: true, paused: false, showsRates: showsRates, recording: recording)
    #expect(running.measuresRates == showsRates)
    #expect(running.ticks == (recording || showsRates))
    #expect(running.idleText.isEmpty)
    let hidden = ReadoutSchedule(
      visible: false, paused: false, showsRates: showsRates, recording: recording)
    #expect(!hidden.ticks && !hidden.measuresRates)
    #expect(hidden.idleText == (recording ? "Recording waiting for the window to be visible" : ""))
    let paused = ReadoutSchedule(
      visible: true, paused: true, showsRates: showsRates, recording: recording)
    #expect(!paused.ticks && !paused.measuresRates)
    #expect(paused.idleText == (recording ? "Recording paused" : ""))
    // Pausing while covered should leave the title untouched.
    #expect(
      ReadoutSchedule(visible: false, paused: true, showsRates: showsRates, recording: recording)
        == hidden)
  }

  @Test func nothingToSayIsAnEmptyLine() {
    #expect(WindowReadout().text.isEmpty)
  }

  @Test(arguments: [
    (0.0, "0:00"), (7.9, "0:07"), (59.99, "0:59"), (60.0, "1:00"), (754.0, "12:34"),
    (3599.0, "59:59"), (3600.0, "1:00:00"), (3723.0, "1:02:03"), (-5.0, "0:00"),
    (Double.nan, "0:00"), (Double.infinity, "0:00"),
  ])
  func aRecordingShowsItsLengthInWholeSeconds(seconds: Double, clock: String) {
    var line = WindowReadout()
    line.recordingSeconds = seconds
    #expect(line.text == "Recording \(clock)")
  }

  @Test func theFrameRateWaitsForItsFirstSample() {
    var line = WindowReadout()
    line.isMeasuring = true
    #expect(line.text == "Measuring frame rate…")
    line.presented = 59.6
    #expect(line.text == "60 fps shown")
    line.p95Milliseconds = 17.06
    #expect(line.text == "60 fps shown · 17.1 ms p95")
  }

  @Test func theEnginesRateStandsBesideTheWindows() {
    var line = WindowReadout()
    line.presented = 30.2
    line.published = 59.8
    #expect(line.text == "30 fps shown · 60 published")
    line.p95Milliseconds = 33.4
    line.recordingSeconds = 5
    #expect(line.text == "Recording 0:05 · 30 fps shown · 60 published · 33.4 ms p95")
    // Without the window's own rate there is nothing to compare it with.
    line.presented = nil
    #expect(line.text == "Recording 0:05")
  }

  @Test func aRecordingComesBeforeTheFrameRate() {
    var line = WindowReadout()
    line.recordingSeconds = 65
    line.presented = 30
    #expect(line.text == "Recording 1:05 · 30 fps shown")
    // The gap between frames means nothing without a rate.
    line.presented = nil
    line.p95Milliseconds = 20
    #expect(line.text == "Recording 1:05")
  }
}

/// Swift Testing cannot call a mutating method inside `#expect`.
private final class Counter {
  private var published = PublishedRate()

  func rate(_ count: UInt64, at time: Double) -> Double? { published.rate(count: count, at: time) }
  func reset() { published.reset() }
}

@Suite("Frames the engine published each second")
struct PublishedRateTests {
  @Test func theFirstReadingHasNoRate() {
    let counter = Counter()
    #expect(counter.rate(1_000, at: 10) == nil)
    #expect(counter.rate(1_060, at: 11) == 60)
    // A late reading still gives frames a second.
    #expect(counter.rate(1_150, at: 12.5) == 60)
    // A still display publishes nothing.
    #expect(counter.rate(1_150, at: 13.5) == 0)
  }

  @Test func anEngineThatStartedAgainCountsAfresh() {
    let counter = Counter()
    #expect(counter.rate(5_000, at: 1) == nil)
    #expect(counter.rate(20, at: 2) == nil)
    #expect(counter.rate(80, at: 3) == 60)
  }

  @Test func aReadingThatIsNotLaterGivesNoRate() {
    let counter = Counter()
    #expect(counter.rate(100, at: 5) == nil)
    #expect(counter.rate(160, at: 5) == nil)
    #expect(counter.rate(220, at: 4) == nil)
    #expect(counter.rate(280, at: 5) == 60)
  }

  /// A hidden window asks nothing. Its first reading afterwards must not average over the gap.
  @Test func aResetForgetsTheLastReading() {
    let counter = Counter()
    #expect(counter.rate(100, at: 1) == nil)
    counter.reset()
    #expect(counter.rate(4_000, at: 60) == nil)
    #expect(counter.rate(4_030, at: 61) == 30)
  }
}
