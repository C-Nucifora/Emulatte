import Testing

@testable import GameControls

@Suite("Mouse-look and fire")
struct MouseLookTests {
  private func captured(_ controls: [Control]) throws -> Rig {
    var rig = try Rig(controls)
    rig.send(.keyDown(Keys.grave))
    rig.send(.keyUp(Keys.grave))
    #expect(rig.engine.isMouseLookCaptured)
    return rig
  }

  @Test func pointerMovesNothingUntilCaptured() throws {
    var rig = try Rig([mouseLook()])
    let used = rig.uses(.pointerDelta(dx: 10, dy: 10))
    #expect(!used)
    #expect(rig.fingers.isEmpty)
  }

  @Test func deltasBecomeOneContinuousDrag() throws {
    var rig = try captured([mouseLook()])
    // Half a pixel per point on a display 500 pixels high.
    let first = rig.send(.pointerDelta(dx: 20, dy: 10))
    let second = rig.send(.pointerDelta(dx: -40, dy: 0))
    #expect(first.events == [.down(750, 250), .move(760, 255)])
    #expect(second.events == [.move(740, 255)])
  }

  @Test func sensitivityAndInversion() throws {
    var rig = try captured([mouseLook(sensitivity: 2, invertY: true)])
    let updates = rig.send(.pointerDelta(dx: 20, dy: 10))
    #expect(updates.events == [.down(750, 250), .move(770, 240)])
  }

  @Test func liftsAtTheEdgeAndRecentresWithoutLosingTravel() throws {
    var rig = try captured([mouseLook()])
    let updates = rig.send(.pointerDelta(dx: 1200, dy: 0))
    #expect(
      updates.events == [
        .down(750, 250), .move(1000, 250), .up(1000, 250),
        .down(750, 250), .move(1000, 250), .up(1000, 250),
        .down(750, 250), .move(850, 250),
      ])
  }

  @Test(arguments: [(37.0, 11.0), (-23.0, 41.0), (5.0, -90.0), (-300.0, -7.0)])
  func dragIsContinuousAcrossManyRecentres(dx: Double, dy: Double) throws {
    var rig = try captured([mouseLook()])
    var updates: [ContactUpdate] = []
    for _ in 0..<200 { updates += rig.send(.pointerDelta(dx: dx, dy: dy)) }

    var travel = Spot(0, 0)
    var last = Spot(0, 0)
    for update in updates {
      // Always inside the region.
      #expect(update.x >= 500 - 1e-6 && update.x <= 1000 + 1e-6)
      #expect(update.y >= -1e-6 && update.y <= 500 + 1e-6)
      if update.phase == .move {
        let step = Spot(update.x - last.x, update.y - last.y)
        // Every segment goes the way the mouse went.
        #expect(abs(step.x * dy - step.y * dx) < 1e-3)
        travel.x += step.x
        travel.y += step.y
      } else if update.phase == .down {
        #expect(Spot(update.x, update.y) == Spot(750, 250))
      }
      last = Spot(update.x, update.y)
    }
    #expect(abs(travel.x - dx * 100) < 1e-6)
    #expect(abs(travel.y - dy * 100) < 1e-6)
    #expect(updates.contains { $0.phase == .up })
    #expect(rig.fingers.count <= 1)
  }

  @Test func enormousDeltaIsBounded() throws {
    var rig = try captured([mouseLook()])
    let updates = rig.send(.pointerDelta(dx: 1e12, dy: 0))
    let broken = rig.send(.pointerDelta(dx: .nan, dy: .infinity))
    #expect(updates.count < 40)
    #expect(broken.isEmpty)
  }

  @Test func toggleKeyEndsCaptureAndLifts() throws {
    var rig = try captured([mouseLook()])
    rig.send(.pointerDelta(dx: 20, dy: 0))
    let off = rig.send(.keyDown(Keys.grave))
    #expect(off.events == [.up(760, 250)])
    #expect(!rig.engine.isMouseLookCaptured)
    let used = rig.uses(.pointerDelta(dx: 20, dy: 0))
    #expect(!used)
  }

  @Test func hostCanSetCapture() throws {
    var rig = try Rig([mouseLook()])
    let on = rig.uses(.setMouseCapture(true))
    #expect(on)
    #expect(rig.engine.isMouseLookCaptured)
    rig.send(.pointerDelta(dx: 2, dy: 0))
    let off = rig.send(.setMouseCapture(false))
    #expect(off.phases == [.up])
    var plain = try Rig([tapButton("t", 0.5, 0.5, .key(1))])
    let without = plain.uses(.setMouseCapture(true))
    #expect(!without)
    #expect(!plain.engine.isMouseLookCaptured)
  }

  @Test func fireWorksOnlyWhileLookingForTheMouse() throws {
    var rig = try Rig([mouseLook(), fireButton()])
    let menuClick = rig.uses(.mouseDown(.left))
    #expect(!menuClick)
    rig.send(.mouseUp(.left))
    rig.send(.keyDown(Keys.grave))
    let shot = rig.send(.mouseDown(.left))
    let drag = rig.send(.pointerDelta(dx: 20, dy: 0))
    let stop = rig.send(.mouseUp(.left))
    #expect(shot.events == [.down(900, 400)])
    #expect(drag.events == [.down(750, 250), .move(760, 250)])
    #expect(stop.events == [.up(900, 400)])
    #expect(rig.fingers.count == 1)
  }

  @Test func endingCaptureReleasesTheMouseFire() throws {
    var rig = try captured([mouseLook(), fireButton()])
    rig.send(.mouseDown(.left))
    rig.send(.pointerDelta(dx: 20, dy: 0))
    rig.send(.keyDown(Keys.grave))
    #expect(rig.fingers.isEmpty)
    let late = rig.send(.mouseUp(.left))
    #expect(late.isEmpty)
  }

  @Test func controllerTriggerFiresWithoutCapture() throws {
    var rig = try Rig([mouseLook(), fireButton()])
    let light = rig.send(.controller(ControllerState(rightTrigger: 0.4)))
    let pulled = rig.send(.controller(ControllerState(rightTrigger: 0.6)))
    let easing = rig.send(.controller(ControllerState(rightTrigger: 0.4)))
    let released = rig.send(.controller(ControllerState(rightTrigger: 0.2)))
    #expect(light.isEmpty)
    #expect(pulled.phases == [.down])
    #expect(easing.isEmpty)
    #expect(released.phases == [.up])
  }

  @Test func controllerStickLooksAround() throws {
    var rig = try Rig([mouseLook()])
    let start = rig.send(.controller(ControllerState(rightX: 1)), at: 0)
    let first = rig.tick(0.1)
    let second = rig.tick(0.2)
    #expect(start.events == [.down(750, 250)])
    // One display height per second.
    #expect(first.events == [.move(800, 250)])
    #expect(second.events == [.move(850, 250)])
    #expect(rig.engine.needsTicks)
    let rest = rig.send(.controller(ControllerState()))
    #expect(rest.phases == [.up])
    #expect(!rig.engine.needsTicks)
  }

  @Test(arguments: [ControllerState(), ControllerState(rightX: 0.1, rightY: 0.1)])
  func releasingALookStickAtTheEdgeDoesNotStartAnotherTouch(rest: ControllerState) throws {
    var rig = try Rig([mouseLook()])
    rig.send(.controller(ControllerState(rightX: 1, rightY: 1)), at: 0)
    rig.run(seconds: 0.7)
    // The diagonal reaches the corner between the last tick and this report.
    let release = rig.send(.controller(rest), at: 0.71)
    #expect(release.events == [.move(1000, 500), .up(1000, 500)])
    #expect(rig.fingers.isEmpty && !rig.engine.needsTicks)
  }

  @Test(arguments: [false, true], [false, true])
  func releasingALookStickAtTheEdgeWhileHoldingAButton(
    initiallyCaptured: Bool, finallyCaptured: Bool
  ) throws {
    var look = mouseLook()
    look.setBindings([.controller(.b)], for: .main)
    var rig = try Rig([look, tapButton("jump", 0.8, 0.8, .controller(.a))])
    rig.send(.setMouseCapture(initiallyCaptured))
    rig.send(.controller(ControllerState(buttons: [.a], rightX: 1)), at: 0)
    rig.run(seconds: 0.45)

    // The stick reaches the edge at 0.50 s. Only a captured mouse keeps the last 15 px.
    var rest = ControllerState(buttons: [.a])
    if initiallyCaptured != finallyCaptured { rest.buttons.insert(.b) }
    let release = rig.send(.controller(rest), at: 0.53)
    #expect(rig.engine.isMouseLookCaptured == finallyCaptured)
    #expect(!rig.engine.needsTicks)
    let edge: [Event] = [.move(1000, 250), .up(1000, 250)]
    if finallyCaptured {
      #expect(release.events == edge + [.down(750, 250), .move(765, 250)])
      #expect(rig.send(.pointerDelta(dx: -20, dy: 0)).events == [.move(755, 250)])
    } else {
      #expect(release.events == edge)
    }
    #expect(rig.send(.controller(ControllerState())).events == [.up(800, 400)])
    let stop = rig.send(.setMouseCapture(false))
    #expect(stop.events == (finallyCaptured ? [.up(755, 250)] : []))
    #expect(rig.fingers.isEmpty)
  }

  @Test(arguments: [false, true])
  func endingCaptureKeepsAnActiveStickDrag(host: Bool) throws {
    var look = mouseLook()
    look.setBindings([.controller(.b)], for: .main)
    var rig = try Rig([look, fireButton()])
    rig.send(.setMouseCapture(true))
    rig.send(.mouseDown(.left))
    rig.send(.pointerDelta(dx: 480, dy: 0))
    rig.send(.controller(ControllerState(rightX: 1)), at: 0)
    let toggle = ControllerState(buttons: [.b], rightX: 1)
    let change = rig.send(host ? .setMouseCapture(false) : .controller(toggle), at: 0.05)
    #expect(
      change.events == [
        .move(1000, 250), .up(1000, 250), .down(750, 250), .move(765, 250), .up(900, 400),
      ])
    #expect(!rig.engine.isMouseLookCaptured && rig.engine.needsTicks)
    #expect(rig.send(.controller(ControllerState())).events == [.up(765, 250)])
    #expect(rig.fingers.isEmpty && !rig.engine.needsTicks)
  }

  @Test func aBlockedLookStickStartsAtTheCenterWhenTheButtonLifts() throws {
    var rig = try Rig([mouseLook(), tapButton("jump", 0.8, 0.8, .controller(.a))])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.controller(ControllerState(buttons: [.a], rightX: 1)))
    let change = rig.send(.controller(ControllerState(rightX: -1)), at: 0.1)
    #expect(change.events == [.up(800, 400), .down(750, 250)])
    let turn = rig.tick(0.2)
    #expect(turn.events == [.move(700, 250)])
  }

  @Test(arguments: [0.0, 1.0])
  func endingCaptureFreesTheLastContactForAButton(rightX: Double) throws {
    var look = mouseLook()
    look.setBindings([.key(Keys.grave), .trigger(.right)], for: .main)
    var rig = try captured([look, tapButton("jump", 0.8, 0.8, .controller(.a))])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.pointerDelta(dx: 20, dy: 0))
    let state = ControllerState(buttons: [.a], rightX: rightX, rightTrigger: 1)
    let change = rig.send(.controller(state))
    #expect(change.events == [.up(760, 250), .down(800, 400)])
    #expect(!rig.engine.isMouseLookCaptured)
  }

  @Test func stickLookDoesNotJumpAfterAStall() throws {
    var rig = try Rig([mouseLook()])
    rig.send(.controller(ControllerState(rightX: 1)), at: 0)
    let late = rig.tick(30)
    #expect(late.events == [.move(800, 250)])
  }

  @Test func joystickLookAndTwoButtonsAtOnce() throws {
    var rig = try captured([
      joystick(travelTime: 0), mouseLook(), fireButton(),
      tapButton("jump", 0.8, 0.5, .key(Keys.space)),
    ])
    rig.send(.keyDown(Keys.w))
    rig.send(.pointerDelta(dx: 20, dy: 0))
    rig.send(.mouseDown(.left))
    rig.send(.keyDown(Keys.space))
    #expect(rig.fingers.count == 4)
    #expect(
      Set(rig.fingers.values.map { Event(.move, $0.x, $0.y).description }) == [
        "move(200.0, 150.0)", "move(760.0, 250.0)", "move(900.0, 400.0)", "move(800.0, 250.0)",
      ])

    let turn = rig.send(.pointerDelta(dx: 0, dy: 20))
    let strafe = rig.send(.keyDown(Keys.d))
    let jumped = rig.send(.keyUp(Keys.space))
    #expect(turn.events == [.move(760, 260)])
    #expect(strafe.events == [.move(270.71, 179.29)])
    #expect(jumped.events == [.up(800, 250)])
    #expect(rig.fingers.count == 3)
    rig.send(.mouseUp(.left))
    rig.send(.keyUp(Keys.w))
    rig.send(.keyUp(Keys.d))
    #expect(rig.fingers.values.map(\.x) == [760])
  }
}
