import Testing

@testable import GameControls

@Suite("Macro recording")
struct MacroRecorderTests {
  private let a = point(0.2, 0.3)
  private let b = point(0.8, 0.6)

  @Test func roundsHoldsAndGapsWithoutLeadingOrTrailingWaits() {
    var recorder = MacroRecorder()
    recorder.begin(at: a, time: 10)
    recorder.end(at: a, time: 10.001)
    recorder.begin(at: b, time: 10.127)
    recorder.end(at: a, time: 10.361)
    recorder.begin(at: a, time: 10.365)
    recorder.end(at: a, time: 10.445)
    #expect(
      recorder.stop() == [
        .tap(at: a, duration: 0.01), .wait(duration: 0.13),
        .swipe(from: b, to: a, duration: 0.23), .tap(at: a, duration: 0.08),
      ])
  }

  @Test func adjacentTapsKeepBothPressesWhenTheGapRoundsToZero() {
    var recorder = MacroRecorder()
    recorder.begin(at: a, time: 0)
    recorder.end(at: a, time: 0.1)
    recorder.begin(at: a, time: 0.103)
    recorder.end(at: a, time: 0.203)
    #expect(recorder.stop() == [.tap(at: a, duration: 0.1), .tap(at: a, duration: 0.1)])
  }

  @Test func dragOutsideEndsAtTheDisplayEdge() {
    var recorder = MacroRecorder()
    recorder.begin(at: a, time: 0)
    recorder.end(at: point(1.2, -0.4), time: 0.2)
    #expect(recorder.stop() == [.swipe(from: a, to: point(1, 0), duration: 0.2)])
  }

  @Test func stoppingDuringADragDropsItsWaitAndIgnoresLateRelease() {
    var recorder = MacroRecorder()
    recorder.begin(at: a, time: 0)
    recorder.end(at: a, time: 1)
    recorder.begin(at: b, time: 2)
    #expect(recorder.stop() == [.tap(at: a, duration: 1)])
    recorder.end(at: a, time: 3)
    #expect(recorder.stop().isEmpty)
  }

  @Test func longPauseAndHoldStayWithinProfileLimits() {
    var recorder = MacroRecorder()
    recorder.begin(at: a, time: 0)
    recorder.end(at: a, time: 61)
    recorder.begin(at: b, time: 121.12)
    recorder.end(at: b, time: 122.12)
    #expect(recorder.shortenedHold)
    #expect(
      recorder.stop() == [
        .tap(at: a, duration: 60), .wait(duration: 60), .wait(duration: 0.12),
        .tap(at: b, duration: 1),
      ])
  }

  @Test func noOrphanWaitWhenTheNextGestureDoesNotFit() {
    var recorder = MacroRecorder()
    for i in 0..<ControlLimits.macroSteps {
      recorder.begin(at: a, time: Double(i))
      recorder.end(at: a, time: Double(i) + 0.5)
      if recorder.isFull { break }
    }
    #expect(recorder.isFull)
    #expect(recorder.steps.count == ControlLimits.macroSteps - 1)
    #expect(recorder.steps.last == .tap(at: a, duration: 0.5))
  }
}
