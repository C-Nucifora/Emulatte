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

@Suite("Mac text for the Android clipboard")
@MainActor
struct ClipboardReadGateTests {
  @Test func aStoppedWatchCannotReadOrForwardText() {
    let gate = ClipboardReadGate()
    gate.start()
    let result = gate.read {
      gate.stop()
      return "late"
    }
    #expect(result == nil)
    #expect(!gate.isWatching)
    let stopped = gate.read {
      Issue.record("Read the pasteboard while sync was off")
      return "private"
    }
    #expect(stopped == nil)
  }

  @Test func aReplacementWatchCannotInheritAnUnfinishedRead() {
    let gate = ClipboardReadGate()
    gate.start()
    let result = gate.read {
      gate.stop()
      gate.start()
      return "old"
    }
    #expect(result == nil)
    #expect(gate.read { "new" } == "new")
  }

  @Test(arguments: [false, true])
  func aSecondWindowMustWaitForThePasteboardOwner(restart: Bool) {
    let gate = ClipboardReadGate()
    gate.start()
    let first = gate.read {
      if restart {
        gate.stop()
        gate.start()
      }
      let nested = gate.read {
        Issue.record("The next window read the same change while the first was waiting")
        return "nested"
      }
      #expect(nested == nil)
      return "first"
    }
    #expect(first == (restart ? nil : "first"))
    #expect(gate.read { "next" } == "next")
  }
}
