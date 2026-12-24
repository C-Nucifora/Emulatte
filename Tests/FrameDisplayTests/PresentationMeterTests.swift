import Foundation
import Synchronization
import Testing

@testable import FrameDisplay

@Suite("Presentation meter")
struct PresentationMeterTests {
  private let clock: TestClock
  private let meter: PresentationMeter

  init() {
    let clock = TestClock()
    self.clock = clock
    meter = PresentationMeter(now: { clock.now })
  }

  @Test(arguments: [60, 120])
  func measuresSteadyRate(hz: Int) {
    let step = 1 / Double(hz)
    for second in 0..<2 {
      for frame in 0..<hz { meter.record(100 + Double(second * hz + frame) * step) }
      expectSample(fps: Double(hz), p95: step * 1_000)
    }
  }

  @Test func countsAHitchInTheSampleHoldingItsSecondFrame() {
    let step = 1.0 / 60
    for frame in 0..<58 { meter.record(100 + Double(frame) * step) }
    expectSample(fps: 58, p95: step * 1_000)

    // Nineteen gaps, so the 95th percentile is the longest one.
    let resumed = 100 + 57 * step + 0.1
    for frame in 0..<19 { meter.record(resumed + Double(frame) * step) }
    expectSample(fps: 19, p95: 100)
  }

  @Test func leavesOutGapsOfAtLeastOneSecond() {
    meter.record(100)
    meter.record(100.999)
    expectSample(fps: 2, p95: 999)
    meter.record(101.999)
    expectSample(fps: 1, p95: nil)
    meter.record(103)
    expectSample(fps: 1, p95: nil)
  }

  @Test func startsAgainAfterAnEmptySample() {
    meter.record(100.8)
    meter.record(100.9)
    expectSample(fps: 2, p95: 100)
    expectSample(fps: 0, p95: nil)
    // Less than a second after the last frame, so only the empty sample
    // can break the sequence.
    meter.record(101.8)
    meter.record(101.85)
    expectSample(fps: 2, p95: 50)
  }

  @Test func sortsAndDeduplicatesCallbacksWithinASample() {
    // Uneven gaps, so arrival order would give a different percentile.
    for time in [100.4, 100.1, 100.1, 100.2, 100.2] { meter.record(time) }
    expectSample(fps: 3, p95: 200)
  }

  @Test func ignoresCallbacksOlderThanTheLastSample() {
    meter.record(100.1)
    meter.record(100.2)
    expectSample(fps: 2, p95: 100)
    for time in [100.15, 100.2, 100.3] { meter.record(time) }
    expectSample(fps: 1, p95: 100)
  }

  @Test(arguments: [Double.nan, .infinity, -.infinity, 0, -1])
  func ignoresInvalidTimes(time: Double) {
    meter.record(time)
    expectSample(fps: 0, p95: nil)
    meter.record(101.1)
    meter.record(time)
    meter.record(101.2)
    expectSample(fps: 2, p95: 100)
  }

  @Test func reportsNothingWhenNoTimeHasPassed() {
    meter.record(100.1)
    expectSample(after: 0, fps: 0, p95: nil)
  }

  private func expectSample(
    after seconds: TimeInterval = 1, fps: Double, p95: Double?,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    clock.advance(by: seconds)
    let sample = meter.sample()
    #expect(abs(sample.fps - fps) < 1e-6, sourceLocation: sourceLocation)
    #expect((sample.p95Milliseconds == nil) == (p95 == nil), sourceLocation: sourceLocation)
    if let actual = sample.p95Milliseconds, let p95 {
      #expect(abs(actual - p95) < 1e-6, sourceLocation: sourceLocation)
    }
  }
}

private final class TestClock: Sendable {
  private let time = Mutex<TimeInterval>(100)

  var now: TimeInterval { time.withLock { $0 } }

  func advance(by seconds: TimeInterval) {
    time.withLock { $0 += seconds }
  }
}
