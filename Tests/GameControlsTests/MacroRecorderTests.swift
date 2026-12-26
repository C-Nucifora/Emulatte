#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import GameControls

@Suite("Macro recording")
struct MacroRecorderTests {
  private let display = CGSize(width: 1000, height: 500)
  private let a = point(0.2, 0.3)
  private let b = point(0.8, 0.6)

  @Test func roundsHoldsAndGapsWithoutLeadingOrTrailingWaits() {
    var recorder = MacroRecorder(tapThreshold: 4)
    recorder.begin(at: a, time: 10)
    recorder.end(at: a, time: 10.001, displaySize: display)
    recorder.begin(at: b, time: 10.127)
    recorder.end(at: a, time: 10.361, displaySize: display)
    recorder.begin(at: a, time: 10.365)
    recorder.end(at: a, time: 10.445, displaySize: display)
    #expect(
      recorder.stop() == [
        .tap(at: a, duration: 0.01), .wait(duration: 0.13),
        .swipe(from: b, to: a, duration: 0.23), .tap(at: a, duration: 0.08),
      ])
  }

  @Test func adjacentTapsKeepBothPressesWhenTheGapRoundsToZero() {
    var recorder = MacroRecorder(tapThreshold: 4)
    recorder.begin(at: a, time: 0)
    recorder.end(at: a, time: 0.1, displaySize: display)
    recorder.begin(at: a, time: 0.103)
    recorder.end(at: a, time: 0.203, displaySize: display)
    #expect(recorder.stop() == [.tap(at: a, duration: 0.1), .tap(at: a, duration: 0.1)])
  }

  @Test(arguments: [2.0, 3.99, 4.01])
  func measuresDriftInDisplayPixels(_ distance: Double) {
    var recorder = MacroRecorder(tapThreshold: 4)
    // A diagonal on a non-square display tests both axis scales.
    let end = point(a.x + distance * 0.6 / display.width, a.y + distance * 0.8 / display.height)
    recorder.begin(at: a, time: 0)
    recorder.end(at: end, time: 0.1, displaySize: display)
    let expected: MacroStep =
      distance < 4
      ? .tap(at: a, duration: 0.1)
      : .swipe(from: a, to: end, duration: 0.1)
    #expect(recorder.stop() == [expected])
  }

  @Test(arguments: [CGSize.zero, CGSize(width: 0, height: 500), CGSize(width: 1000, height: -1)])
  func missingDisplaySizeRequiresAnExactTap(_ size: CGSize) {
    var recorder = MacroRecorder(tapThreshold: 4)
    let near = point(a.x + 0.001, a.y + 0.001)
    recorder.begin(at: a, time: 0)
    recorder.end(at: a, time: 1, displaySize: size)
    recorder.begin(at: a, time: 1)
    recorder.end(at: near, time: 2, displaySize: size)
    #expect(recorder.stop() == [.tap(at: a, duration: 1), .swipe(from: a, to: near, duration: 1)])
  }

  @Test func dragOutsideEndsAtTheDisplayEdge() {
    var recorder = MacroRecorder(tapThreshold: 4)
    recorder.begin(at: a, time: 0)
    recorder.end(at: point(1.2, -0.4), time: 0.2, displaySize: display)
    #expect(recorder.stop() == [.swipe(from: a, to: point(1, 0), duration: 0.2)])
  }

  @Test func stoppingDuringADragDropsItsWaitAndIgnoresLateRelease() {
    var recorder = MacroRecorder(tapThreshold: 4)
    recorder.begin(at: a, time: 0)
    recorder.end(at: a, time: 1, displaySize: display)
    recorder.begin(at: b, time: 2)
    #expect(recorder.stop() == [.tap(at: a, duration: 1)])
    recorder.end(at: a, time: 3, displaySize: display)
    #expect(recorder.stop().isEmpty)
  }

  @Test func longPauseAndHoldStayWithinProfileLimits() {
    var recorder = MacroRecorder(tapThreshold: 4)
    recorder.begin(at: a, time: 0)
    recorder.end(at: a, time: 61, displaySize: display)
    recorder.begin(at: b, time: 121.12)
    recorder.end(at: b, time: 122.12, displaySize: display)
    #expect(recorder.shortenedHold)
    #expect(
      recorder.stop() == [
        .tap(at: a, duration: 60), .wait(duration: 60), .wait(duration: 0.12),
        .tap(at: b, duration: 1),
      ])
  }

  @Test func noOrphanWaitWhenTheNextGestureDoesNotFit() {
    var recorder = MacroRecorder(tapThreshold: 4)
    for i in 0..<ControlLimits.macroSteps {
      recorder.begin(at: a, time: Double(i))
      recorder.end(at: a, time: Double(i) + 0.5, displaySize: display)
      if recorder.isFull { break }
    }
    #expect(recorder.isFull)
    #expect(recorder.steps.count == ControlLimits.macroSteps - 1)
    #expect(recorder.steps.last == .tap(at: a, duration: 0.5))
  }
}
