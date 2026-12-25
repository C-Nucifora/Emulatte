import Testing

@testable import PlayerCore

@Suite("Android text for the Mac clipboard")
struct ClipboardGateTests {
  private let start = ContinuousClock.now

  @Test func nothingIsTakenBeforeAnAndroidWindowWasInFront() {
    var gate = ClipboardGate()
    #expect(!gate.accepts(at: start))
    gate.androidWindow(isFront: false, at: start)
    #expect(!gate.accepts(at: start))
  }

  @Test func textIsTakenOnlyInFrontAndForAMomentAfter() {
    var gate = ClipboardGate()
    gate.androidWindow(isFront: true, at: start)
    #expect(gate.accepts(at: start + .seconds(3600)))
    let left = start + .seconds(3600)
    gate.androidWindow(isFront: false, at: left)
    #expect(gate.accepts(at: left + .milliseconds(900)))
    #expect(!gate.accepts(at: left + ClipboardGate.grace))
    // Moving between Mac apps doesn't start the moment again.
    gate.androidWindow(isFront: false, at: left + .seconds(5))
    #expect(!gate.accepts(at: left + .seconds(5)))
    gate.androidWindow(isFront: true, at: left + .seconds(6))
    #expect(gate.accepts(at: left + .seconds(6)))
  }
}
