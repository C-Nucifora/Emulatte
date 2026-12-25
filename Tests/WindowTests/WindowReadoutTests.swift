import Testing

@testable import PlayerWindows

@Suite("The line under a window's title")
struct WindowReadoutTests {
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
    #expect(line.text == "60 fps")
    line.p95Milliseconds = 17.06
    #expect(line.text == "60 fps · 17.1 ms p95")
  }

  @Test func aRecordingComesBeforeTheFrameRate() {
    var line = WindowReadout()
    line.recordingSeconds = 65
    line.presented = 30
    #expect(line.text == "Recording 1:05 · 30 fps")
    // The gap between frames means nothing without a rate.
    line.presented = nil
    line.p95Milliseconds = 20
    #expect(line.text == "Recording 1:05")
  }
}
