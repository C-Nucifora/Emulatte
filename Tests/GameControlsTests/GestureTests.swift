import Testing

@testable import GameControls

@Suite("Swipes and macros")
struct SwipeTests {
  private func swipe(_ bindings: [InputBinding], angle: Double = 270) -> Control {
    Control(
      id: "swipe", label: "Swipe",
      kind: .swipe(
        SwipeControl(
          from: point(0.5, 0.5), angle: angle, distance: 0.2, duration: 0.1, bindings: bindings)))
  }

  private var macro: Control {
    Control(
      id: "combo", label: "Combo",
      kind: .macro(
        MacroControl(
          bindings: [.key(Keys.r), .controller(.y)],
          steps: [
            .tap(at: point(0.1, 0.1), duration: 0.1),
            .wait(duration: 0.2),
            .swipe(from: point(0, 0.5), to: point(1, 0.5), duration: 0.1),
          ])))
  }

  @Test(
    arguments: [
      (0.0, 600.0, 250.0), (90.0, 500.0, 350.0), (180.0, 400.0, 250.0), (270.0, 500.0, 150.0),
    ])
  func swipeGoesItsDirectionAndDistance(angle: Double, x: Double, y: Double) throws {
    var rig = try Rig([swipe([.key(Keys.e)], angle: angle)])
    let down = rig.send(.keyDown(Keys.e), at: 0)
    let release = rig.send(.keyUp(Keys.e))
    let middle = rig.tick(0.05)
    let end = rig.tick(0.1)
    #expect(down.events == [.down(500, 250)])
    #expect(release.isEmpty)
    #expect(middle.events == [.move((500 + x) / 2, (250 + y) / 2)])
    #expect(end.events == [.move(x, y), .up(x, y)])
    #expect(!rig.engine.needsTicks)
  }

  @Test func scrollWheelSwipes() throws {
    var rig = try Rig([swipe([.scroll(.up)])])
    let down = rig.uses(.scroll(dx: 0, dy: 1))
    #expect(down)
    #expect(rig.fingers.count == 1)
    rig.run(seconds: 0.2)
    #expect(rig.fingers.isEmpty)
    let other = rig.uses(.scroll(dx: 0, dy: -1))
    #expect(!other)
  }

  @Test func smallScrollsAddUpToOneStep() throws {
    var rig = try Rig([swipe([.scroll(.up)])])
    let first = rig.send(.scroll(dx: 0, dy: 0.4))
    let second = rig.send(.scroll(dx: 0, dy: 0.4))
    let third = rig.send(.scroll(dx: 0, dy: 0.4))
    #expect(first.isEmpty)
    #expect(second.isEmpty)
    #expect(third.phases == [.down])
  }

  @Test func oneLongScrollSwipesOnce() throws {
    var rig = try Rig([swipe([.scroll(.left)])])
    var updates = rig.send(.scroll(dx: 25, dy: 0), at: 0)
    updates += rig.run(seconds: 1)
    #expect(updates.filter { $0.phase == .down }.count == 1)
  }

  @Test func pressDuringASwipeRunsItOnceMore() throws {
    var rig = try Rig([swipe([.key(Keys.e)])])
    var updates: [ContactUpdate] = []
    for _ in 0..<3 {
      updates += rig.send(.keyDown(Keys.e))
      updates += rig.send(.keyUp(Keys.e))
    }
    updates += rig.run(seconds: 1)
    #expect(updates.filter { $0.phase == .down }.count == 2)
    #expect(updates.filter { $0.phase == .up }.count == 2)
  }

  @Test(
    arguments: [
      (GameInput.keyDown(Keys.space), GameInput.keyUp(Keys.space)),
      (.keyDown(Keys.space), .keysUp([Keys.space])),
      (.mouseDown(.middle), .mouseUp(.middle)),
      (.controller(ControllerState(buttons: [.a])), .controller(ControllerState())),
    ])
  func aDueSwipeUsesTheContactReleasedAtTheEndOfAWait(press: GameInput, release: GameInput) throws {
    let hold = tapButton("hold", 0.8, 0.8, .key(Keys.space), .mouse(.middle), .controller(.a))
    var rig = try Rig([macro, hold])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.keyDown(Keys.r))
    rig.tick(0.1)
    #expect(rig.send(press).events == [.down(800, 400)])
    #expect(rig.send(release, at: 0.3).events == [.up(800, 400), .down(0, 250)])
    #expect(rig.tick(0.4).events == [.move(1000, 250), .up(1000, 250)])
    #expect(!rig.engine.needsTicks)
  }

  @Test(arguments: [false, true])
  func aDueSwipeCanStartWhenATrackpadGestureEnds(rotate: Bool) throws {
    var rig = try Rig([pinchControl(), macro])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 2))
    rig.send(.keyDown(Keys.r))
    rig.tick(0.1)
    rig.send(rotate ? .rotate(degrees: 5, phase: .began) : .magnify(0.2, phase: .began))
    let end: GameInput = rotate ? .rotate(degrees: 0, phase: .ended) : .magnify(0, phase: .ended)
    #expect(rig.send(end, at: 0.3).phases == [.up, .up, .down])
    #expect(rig.tick(0.4).events == [.move(1000, 250), .up(1000, 250)])
    #expect(!rig.engine.needsTicks)
  }

  @Test func aDueSwipeCanStartWhenMouseCaptureEnds() throws {
    var rig = try Rig([mouseLook(), macro])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.keyDown(Keys.r))
    rig.tick(0.1)
    rig.send(.setMouseCapture(true))
    rig.send(.pointerDelta(dx: 20, dy: 0))
    #expect(rig.send(.setMouseCapture(false), at: 0.3).events == [.up(760, 250), .down(0, 250)])
    #expect(rig.tick(0.4).events == [.move(1000, 250), .up(1000, 250)])
    #expect(!rig.engine.needsTicks)
  }

  @Test(arguments: [[Keys.space, Keys.w], [Keys.w, Keys.space]])
  func aWaitingJoystickYieldsToASwipeWhenKeysLiftTogether(keys: [UInt16]) throws {
    let hold = tapButton("hold", 0.8, 0.8, .key(Keys.space))
    var rig = try Rig([joystick(travelTime: 0), macro, hold])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.keyDown(Keys.r))
    rig.tick(0.1)
    rig.send(.keyDown(Keys.space))
    rig.send(.keyDown(Keys.w))
    rig.send(.keyDown(Keys.d))
    #expect(rig.send(.keysUp(keys), at: 0.3).events == [.up(800, 400), .down(0, 250)])
    #expect(
      rig.tick(0.4).events == [.move(1000, 250), .up(1000, 250), .down(200, 250), .move(300, 250)])
    #expect(rig.send(.keyUp(Keys.d)).events == [.up(300, 250)])
    #expect(!rig.engine.needsTicks)
  }

  @Test(arguments: [false, true])
  func aDueMacroCanUseTheLastContactWhenAnotherSwipeEnds(macroFirst: Bool) throws {
    let drag = swipe([.key(Keys.e)])
    var rig = try Rig(macroFirst ? [macro, drag] : [drag, macro])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.keyDown(Keys.r))
    rig.tick(0.1)
    #expect(rig.send(.keyDown(Keys.e), at: 0.2).events == [.down(500, 250)])
    #expect(rig.tick(0.3).events == [.move(500, 150), .up(500, 150), .down(0, 250)])
    #expect(rig.tick(0.4).events == [.move(1000, 250), .up(1000, 250)])
    #expect(!rig.engine.needsTicks)
  }

  @Test func macroRunsItsStepsInTime() throws {
    var rig = try Rig([macro])
    let start = rig.send(.keyDown(Keys.r), at: 0)
    rig.send(.keyUp(Keys.r))
    let tapEnd = rig.tick(0.1)
    let waiting = rig.tick(0.2)
    let swipeStart = rig.tick(0.3)
    let swipeMiddle = rig.tick(0.35)
    let swipeEnd = rig.tick(0.4)
    #expect(start.events == [.down(100, 50)])
    #expect(tapEnd.events == [.up(100, 50)])
    #expect(waiting.isEmpty)
    #expect(swipeStart.events == [.down(0, 250)])
    #expect(swipeMiddle.events == [.move(500, 250)])
    #expect(swipeEnd.events == [.move(1000, 250), .up(1000, 250)])
    #expect(!rig.engine.needsTicks)
  }

  @Test(arguments: MacroSpeed.allCases)
  func scalesEveryStepAndRestartsAtTheFirst(_ speed: MacroSpeed) throws {
    var control = macro
    guard case .macro(var body) = control.kind else { return }
    body.repeatCount = 2
    body.speed = speed
    body.bindings = [.scroll(.up)]
    control.kind = .macro(body)
    var rig = try Rig([control])
    let unit = 0.1 / speed.rawValue
    #expect(rig.send(.scroll(dx: 0, dy: 1)).phases == [.down])
    for run in 0..<2 {
      let start = Double(run) * 4 * unit
      #expect(rig.tick(start + 0.99 * unit).isEmpty)
      #expect(rig.tick(start + unit).phases == [.up])
      #expect(rig.tick(start + 2.99 * unit).isEmpty)
      #expect(rig.tick(start + 3 * unit).phases == [.down])
      #expect(rig.tick(start + 3.5 * unit).events == [.move(500, 250)])
      let end = rig.tick(start + 4 * unit)
      #expect(end.phases == (run == 0 ? [.move, .up, .down] : [.move, .up]))
    }
    #expect(!rig.engine.needsTicks)
  }

  @Test func halfSpeedDoublesTheLongestHoldAndWait() throws {
    let body = MacroControl(
      bindings: [.key(Keys.r)], steps: [.tap(at: point(0, 0), duration: 60), .wait(duration: 60)],
      speed: .half)
    var rig = try Rig([Control(id: "a", label: "Slow", kind: .macro(body))])
    rig.send(.keyDown(Keys.r))
    #expect(rig.tick(119.99).isEmpty)
    #expect(rig.tick(120).phases == [.up])
    rig.tick(239.99)
    #expect(rig.engine.needsTicks)
    rig.tick(240)
    #expect(!rig.engine.needsTicks)
  }

  @Test func maximumCountEndsWithoutAnotherPress() throws {
    let body = MacroControl(
      bindings: [.controller(.y)], steps: [.tap(at: point(0, 0), duration: 0.01)],
      repeatCount: 999, speed: .quadruple)
    var rig = try Rig([Control(id: "a", label: "Tap", kind: .macro(body))])
    var events = rig.send(.controller(ControllerState(buttons: [.y])))
    for i in 1...999 { events += rig.tick(Double(i) * 0.01) }
    #expect(events.filter { $0.phase == .down }.count == 999)
    #expect(events.filter { $0.phase == .up }.count == 999)
    #expect(!rig.engine.needsTicks)
  }

  @Test func focusLossWinsOverADueRepeat() throws {
    let body = MacroControl(
      bindings: [.key(Keys.r)], steps: [.wait(duration: 0), .tap(at: point(0, 0), duration: 1)],
      repeatCount: 2)
    var rig = try Rig([Control(id: "a", label: "Tap", kind: .macro(body))])
    rig.send(.keyDown(Keys.r))
    #expect(rig.send(.focusLost, at: 1).isEmpty)
    #expect(!rig.engine.needsTicks)
  }

  @Test func lateTickDoesNotSkipSteps() throws {
    var rig = try Rig([macro])
    rig.send(.controller(ControllerState(buttons: [.y])), at: 0)
    let first = rig.tick(10)
    let second = rig.tick(20)
    let third = rig.tick(30)
    #expect(first.phases == [.up])
    #expect(second.phases == [.down])
    #expect(third.phases == [.move, .up])
  }
}

@Suite("Pinch and rotate")
struct PinchTests {
  @Test func magnifySpreadsTwoFingers() throws {
    var rig = try Rig([pinchControl()])
    let began = rig.send(.magnify(0, phase: .began))
    let first = rig.send(.magnify(0.5, phase: .changed))
    let second = rig.send(.magnify(0.5, phase: .changed))
    let ended = rig.send(.magnify(0, phase: .ended))
    #expect(began.isEmpty)
    #expect(
      first.events == [.down(560, 250), .down(440, 250), .move(590, 250), .move(410, 250)])
    #expect(second.events == [.move(635, 250), .move(365, 250)])
    #expect(ended.events == [.up(635, 250), .up(365, 250)])
  }

  @Test func pinchingInStartsWide() throws {
    var rig = try Rig([pinchControl()])
    let updates = rig.send(.magnify(-0.2, phase: .began))
    #expect(
      updates.events == [.down(700, 250), .down(300, 250), .move(660, 250), .move(340, 250)])
  }

  @Test func runningOutOfRoomStartsAnotherStroke() throws {
    var rig = try Rig([pinchControl()])
    rig.send(.magnify(0.5, phase: .began))
    rig.send(.magnify(0.5, phase: .changed))
    // 202.5 pixels would be past the limit of 200.
    let over = rig.send(.magnify(0.5, phase: .changed))
    #expect(over.phases == [.move, .move, .up, .up, .down, .down, .move, .move])
    #expect(over.events[0] == .move(700, 250))
    #expect(over.events[4] == .down(560, 250))
    #expect(over.events[6] == .move(560.75, 250))
  }

  @Test func rotationTurnsTheFingers() throws {
    var rig = try Rig([pinchControl()])
    // AppKit counts counterclockwise as positive, so this is clockwise.
    let updates = rig.send(.rotate(degrees: -90, phase: .began))
    #expect(updates.events.prefix(2) == [.down(630, 250), .down(370, 250)])
    #expect(updates.events.suffix(2) == [.move(500, 380), .move(500, 120)])
    #expect(updates.filter { $0.phase == .move }.count == 6)
  }

  @Test func fingersStayWhileEitherGestureContinues() throws {
    var rig = try Rig([pinchControl()])
    rig.send(.magnify(0.2, phase: .began))
    rig.send(.rotate(degrees: 5, phase: .began))
    let magnifyEnded = rig.send(.magnify(0, phase: .ended))
    let rotateEnded = rig.send(.rotate(degrees: 0, phase: .ended))
    #expect(magnifyEnded.isEmpty)
    #expect(rotateEnded.phases == [.up, .up])
  }

  @Test func endingWithoutAGestureDoesNothing() throws {
    var rig = try Rig([pinchControl()])
    let magnify = rig.send(.magnify(0.2, phase: .ended))
    let rotate = rig.send(.rotate(degrees: 4, phase: .ended))
    #expect(magnify.isEmpty)
    #expect(rotate.isEmpty)
  }

  @Test func keysZoom() throws {
    var rig = try Rig([pinchControl()])
    let down = rig.send(.keyDown(24), at: 0)
    #expect(down.events == [.down(560, 250), .down(440, 250)])
    #expect(rig.engine.needsTicks)
    // One doubling per second: 2 to the power 0.1 after a tenth.
    let moved = rig.tick(0.1)
    #expect(moved.events == [.move(564.31, 250), .move(435.69, 250)])
    let up = rig.send(.keyUp(24))
    #expect(up.phases == [.up, .up])
    #expect(!rig.engine.needsTicks)
  }

  @Test func keysRotateBothWays() throws {
    var rig = try Rig([pinchControl()])
    rig.send(.keyDown(30), at: 0)
    let clockwise = rig.tick(0.1)
    rig.send(.keyUp(30))
    rig.send(.keyDown(33), at: 1)
    let counter = rig.tick(1.1)
    // Nine degrees from level, 130 pixels out.
    #expect(clockwise.events.first == .move(628.4, 270.34))
    #expect(counter.events.first == .move(628.4, 229.66))
  }

  @Test func heldZoomCrossesTheLimit() throws {
    var rig = try Rig([pinchControl()])
    rig.send(.keyDown(27), at: 0)
    let updates = rig.run(seconds: 4)
    #expect(updates.contains { $0.phase == .up })
    #expect(rig.fingers.count == 2)
    rig.send(.keyUp(27))
    #expect(rig.fingers.isEmpty)
  }

  @Test func zoomKeyDuringATrackpadGestureDoesNotJump() throws {
    var rig = try Rig([pinchControl()])
    rig.send(.magnify(0.5, phase: .began), at: 0)
    let pressed = rig.send(.keyDown(24), at: 5)
    let ticked = rig.tick(5.1)
    #expect(pressed.isEmpty)
    // A tenth of a second of zoom from 90 pixels.
    #expect(ticked.events == [.move(596.46, 250), .move(403.54, 250)])
  }

  @Test func gestureNeedsAPinchControl() throws {
    var rig = try Rig([tapButton("t", 0.5, 0.5, .key(1))])
    let magnify = rig.uses(.magnify(0.2, phase: .began))
    let rotate = rig.uses(.rotate(degrees: 5, phase: .began))
    #expect(!magnify)
    #expect(!rotate)
    #expect(rig.fingers.isEmpty)
  }
}
