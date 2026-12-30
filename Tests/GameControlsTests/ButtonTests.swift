import Testing

@testable import GameControls

@Suite("Tap, hold-to-toggle and turbo buttons")
struct ButtonTests {
  private func toggle(_ bindings: [InputBinding]) -> Control {
    Control(
      id: "hold", label: "Hold",
      kind: .toggle(ButtonControl(at: point(0.5, 0.5), bindings: bindings)))
  }

  private func turbo(rate: Double = 10) -> Control {
    Control(
      id: "turbo", label: "Turbo",
      kind: .turbo(
        TurboControl(at: point(0.5, 0.5), bindings: [.key(Keys.e)], tapsPerSecond: rate)))
  }

  @Test func tapFollowsItsKey() throws {
    var rig = try Rig([tapButton("jump", 0.8, 0.8, .key(Keys.space))])
    let down = rig.send(.keyDown(Keys.space))
    let repeated = rig.send(.keyDown(Keys.space))
    let up = rig.send(.keyUp(Keys.space))
    let again = rig.send(.keyUp(Keys.space))
    #expect(down.events == [.down(800, 400)])
    #expect(repeated.isEmpty)
    #expect(up.events == [.up(800, 400)])
    #expect(again.isEmpty)
  }

  @Test func onlyBoundInputsAreConsumed() throws {
    var rig = try Rig([tapButton("jump", 0.8, 0.8, .key(Keys.space))])
    let bound = rig.uses(.keyDown(Keys.space))
    let repeated = rig.uses(.keyDown(Keys.space))
    let released = rig.uses(.keyUp(Keys.space))
    let other = rig.uses(.keyDown(Keys.w))
    let click = rig.uses(.mouseDown(.left))
    #expect(bound)
    #expect(repeated)
    #expect(released)
    #expect(!other)
    #expect(!click)
  }

  @Test func tapStaysDownUntilEveryBindingIsReleased() throws {
    var rig = try Rig([
      tapButton("jump", 0.8, 0.8, .key(Keys.space), .mouse(.middle), .controller(.a))
    ])
    rig.send(.keyDown(Keys.space))
    let second = rig.send(.mouseDown(.middle))
    let first = rig.send(.keyUp(Keys.space))
    let last = rig.send(.mouseUp(.middle))
    #expect(second.isEmpty)
    #expect(first.isEmpty)
    #expect(last.phases == [.up])
  }

  @Test func switchingBindingsOfOneButtonKeepsTheTouchDown() throws {
    var rig = try Rig([
      tapButton("jump", 0.8, 0.8, .controller(.a), .trigger(.right))
    ])
    rig.send(.controller(ControllerState(buttons: [.a])))
    let change = rig.send(.controller(ControllerState(rightTrigger: 1)))
    let end = rig.send(.controller(ControllerState()))
    #expect(change.isEmpty)
    #expect(end.events == [.up(800, 400)])
  }

  @Test func aDifferentButtonCanReuseTheLastContactInOneReport() throws {
    var rig = try Rig([
      tapButton("jump", 0.8, 0.8, .trigger(.right)),
      tapButton("run", 0.3, 0.2, .controller(.a)),
    ])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.controller(ControllerState(rightTrigger: 1)))
    let change = rig.send(.controller(ControllerState(buttons: [.a])))
    #expect(change.events == [.up(800, 400), .down(300, 100)])
  }

  @Test(arguments: [false, true])
  func changingDirectionWhileWaitingLeavesTheContactForTheNewButton(pinch: Bool) throws {
    var gesture = pinch ? pinchControl() : joystick(travelTime: 0, stick: nil)
    gesture.setBindings([.controller(.dpadUp)], for: pinch ? .zoomIn : .up)
    gesture.setBindings([.controller(.dpadRight)], for: pinch ? .zoomOut : .right)
    var rig = try Rig([
      gesture, tapButton("jump", 0.8, 0.8, .controller(.a)),
      tapButton("run", 0.3, 0.2, .controller(.b)),
    ])
    rig.send(.reserveContacts(ControlEngine.contactLimit - (pinch ? 2 : 1)))
    rig.send(.controller(ControllerState(buttons: [.a, .dpadUp])))
    let change = rig.send(.controller(ControllerState(buttons: [.b, .dpadRight])))
    #expect(change.events == [.up(800, 400), .down(300, 100)])
    let retry = rig.send(.controller(ControllerState(buttons: [.dpadRight])))
    #expect(retry.phases == (pinch ? [.up, .down, .down] : [.up, .down, .move]))
  }

  @Test(arguments: [false, true])
  func centeringAStickFreesTheContactForAButton(look: Bool) throws {
    var rig = try Rig([
      look ? mouseLook(stick: .left) : joystick(travelTime: 0),
      tapButton("jump", 0.8, 0.8, .controller(.a)),
    ])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.controller(ControllerState(leftX: 1)))
    let change = rig.send(.controller(ControllerState(buttons: [.a])))
    #expect(change.events == [.up(look ? 750 : 300, 250), .down(800, 400)])
  }

  @Test func aZeroWaitMacroTapsBeforeTheStickTakesTheLastContact() throws {
    let body = MacroControl(
      bindings: [.controller(.a)],
      steps: [.wait(duration: 0), .tap(at: point(0.8, 0.8), duration: 0.1)])
    let macro = Control(id: "jump", label: "Jump", kind: .macro(body))
    var rig = try Rig([macro, joystick(travelTime: 0)])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    let press = rig.send(.controller(ControllerState(buttons: [.a], leftX: 1)))
    #expect(press.events == [.down(800, 400)])
    #expect(rig.tick(0.1).events == [.up(800, 400), .down(200, 250), .move(300, 250)])
  }

  @Test func aMacroWithTwoButtonsAdvancesOnlyOncePerReport() throws {
    let body = MacroControl(
      bindings: [.controller(.a), .controller(.b)],
      steps: [.wait(duration: 0), .wait(duration: 0), .tap(at: point(0.8, 0.8), duration: 0.1)])
    let macro = Control(id: "jump", label: "Jump", kind: .macro(body))
    var rig = try Rig([macro])
    #expect(rig.send(.controller(ControllerState(buttons: [.a, .b]))).isEmpty)
    #expect(rig.tick(0.01).events == [.down(800, 400)])
    #expect(rig.tick(0.11).events == [.up(800, 400)])
    #expect(!rig.engine.needsTicks)
  }

  @Test func aPositiveWaitDoesNotHoldUpTheStick() throws {
    let body = MacroControl(
      bindings: [.controller(.a)],
      steps: [.wait(duration: 0.1), .tap(at: point(0.8, 0.8), duration: 0.1)])
    let macro = Control(id: "jump", label: "Jump", kind: .macro(body))
    var rig = try Rig([macro, joystick(travelTime: 0)])
    let press = rig.send(.controller(ControllerState(buttons: [.a], leftX: 1)))
    #expect(press.events == [.down(200, 250), .move(300, 250)])
    #expect(rig.tick(0.1).events == [.down(800, 400)])
    #expect(rig.tick(0.2).events == [.up(800, 400)])
  }

  @Test(arguments: [false, true])
  func aDueMacroUsesTheContactFreedByDisconnect(look: Bool) throws {
    let body = MacroControl(
      bindings: [.controller(.a)],
      steps: [.wait(duration: 0.1), .tap(at: point(0.8, 0.8), duration: 0.1)])
    let macro = Control(id: "jump", label: "Jump", kind: .macro(body))
    var rig = try Rig([macro, look ? mouseLook(stick: .left) : joystick(travelTime: 0)])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.controller(ControllerState(buttons: [.a], leftX: 1)))
    let disconnect = rig.send(.controller(ControllerState()), at: 0.1)
    let release: [Event] = look ? [.move(800, 250), .up(800, 250)] : [.up(300, 250)]
    #expect(disconnect.events == release + [.down(800, 400)])
    #expect(rig.tick(0.2).events == [.up(800, 400)])
    #expect(!rig.engine.needsTicks)
  }

  @Test(arguments: [false, true])
  func aDueMacroUsesTheContactFreedByATurboLift(macroFirst: Bool) throws {
    let body = MacroControl(
      bindings: [.key(Keys.r)],
      steps: [.wait(duration: 0.05), .tap(at: point(0.8, 0.8), duration: 0.1)])
    let macro = Control(id: "jump", label: "Jump", kind: .macro(body))
    var rig = try Rig(macroFirst ? [macro, turbo()] : [turbo(), macro])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.keyDown(Keys.e))
    rig.send(.keyDown(Keys.r))
    #expect(rig.tick(0.05).events == [.up(500, 250), .down(800, 400)])
    #expect(rig.send(.keyUp(Keys.e), at: 0.1).isEmpty)
    #expect(rig.tick(0.15).events == [.up(800, 400)])
    #expect(!rig.engine.needsTicks)
  }

  @Test func releasingABlockedDiagonalDoesNotStartIt() throws {
    var stick = joystick(travelTime: 0, stick: nil)
    stick.setBindings([.controller(.dpadUp)], for: .up)
    stick.setBindings([.controller(.dpadRight)], for: .right)
    var rig = try Rig([stick, tapButton("jump", 0.8, 0.8, .controller(.a))])
    rig.send(.reserveContacts(ControlEngine.contactLimit))
    rig.send(.controller(ControllerState(buttons: [.dpadUp, .dpadRight])))
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    let change = rig.send(.controller(ControllerState(buttons: [.a])))
    #expect(change.events == [.down(800, 400)])
  }

  @Test func simultaneousBindingsTurnOffAToggleBeforeAnotherButtonPresses() throws {
    var rig = try Rig([
      toggle([.controller(.b), .trigger(.right)]),
      tapButton("jump", 0.8, 0.8, .controller(.a)),
    ])
    rig.send(.reserveContacts(ControlEngine.contactLimit - 1))
    rig.send(.controller(ControllerState(rightTrigger: 1)))
    rig.send(.controller(ControllerState()))
    let change = rig.send(.controller(ControllerState(buttons: [.a, .b], rightTrigger: 1)))
    #expect(change.events == [.up(500, 250), .down(800, 400)])
  }

  @Test func theFirstControlThatBindsAnInputWins() throws {
    var rig = try Rig([
      tapButton("first", 0.1, 0.2, .key(Keys.e)), tapButton("second", 0.9, 0.2, .key(Keys.e)),
    ])
    let down = rig.send(.keyDown(Keys.e))
    #expect(down.events == [.down(100, 100)])
  }

  @Test func toggleHoldsUntilTheNextPress() throws {
    var rig = try Rig([toggle([.key(Keys.e)])])
    let on = rig.send(.keyDown(Keys.e))
    let released = rig.send(.keyUp(Keys.e))
    let off = rig.send(.keyDown(Keys.e))
    let releasedAgain = rig.send(.keyUp(Keys.e))
    #expect(on.events == [.down(500, 250)])
    #expect(released.isEmpty)
    #expect(off.events == [.up(500, 250)])
    #expect(releasedAgain.isEmpty)
    #expect(!rig.engine.needsTicks)
  }

  @Test func turboAlternatesOnSchedule() throws {
    var rig = try Rig([turbo()])
    #expect(!rig.engine.needsTicks)
    let start = rig.send(.keyDown(Keys.e), at: 0)
    #expect(start.phases == [.down])
    #expect(rig.engine.needsTicks)
    let early = rig.tick(0.03)
    let first = rig.tick(0.05)
    let second = rig.tick(0.1)
    let third = rig.tick(0.15)
    #expect(early.isEmpty)
    #expect(first.phases == [.up])
    #expect(second.phases == [.down])
    #expect(third.phases == [.up])
    let release = rig.send(.keyUp(Keys.e), at: 0.16)
    let later = rig.run(seconds: 1)
    #expect(release.isEmpty)
    #expect(later.isEmpty)
    #expect(!rig.engine.needsTicks)
  }

  @Test func turboDoesNotCatchUpInABurstAfterAGap() throws {
    var rig = try Rig([turbo()])
    rig.send(.keyDown(Keys.e), at: 0)
    rig.tick(0.05)
    let afterGap = rig.tick(5)
    let tooSoon = rig.tick(5.01)
    let next = rig.tick(5.05)
    #expect(afterGap.phases == [.down])
    #expect(tooSoon.isEmpty)
    #expect(next.phases == [.up])
  }

  @Test(arguments: [(5.0, 6), (10.0, 11), (15.0, 16)])
  func turboKeepsItsRateOverManyTicks(rate: Double, taps: Int) throws {
    var rig = try Rig([turbo(rate: rate)])
    var updates = rig.send(.keyDown(Keys.e), at: 0)
    updates += rig.run(seconds: 1)
    // The first tap is at zero, so one second holds one more than the rate.
    #expect(updates.filter { $0.phase == .down }.count == taps)
  }

  @Test func releasingTurboMidTapLifts() throws {
    var rig = try Rig([turbo()])
    rig.send(.keyDown(Keys.e), at: 0)
    let release = rig.send(.keyUp(Keys.e), at: 0.02)
    #expect(release.phases == [.up])
    #expect(!rig.engine.needsTicks)
  }

  @Test(arguments: [0.1, 0.12, 5.0])
  func releasingTurboBeforeTheNextTickDoesNotFireAgain(at time: Double) throws {
    for (binding, press, release): (InputBinding, GameInput, GameInput) in [
      (.key(Keys.e), .keyDown(Keys.e), .keyUp(Keys.e)),
      (.key(Keys.e), .keyDown(Keys.e), .keysUp([Keys.e])),
      (.mouse(.left), .mouseDown(.left), .mouseUp(.left)),
      (.controller(.a), .controller(ControllerState(buttons: [.a])), .controller(ControllerState())),
    ] {
      let body = TurboControl(at: point(0.5, 0.5), bindings: [binding], tapsPerSecond: 10)
      var rig = try Rig([Control(id: "turbo", label: "Turbo", kind: .turbo(body))])
      #expect(rig.send(press, at: 0).phases == [.down])
      #expect(rig.tick(0.05).phases == [.up])
      #expect(rig.send(release, at: time).isEmpty)
      #expect(!rig.engine.needsTicks && rig.tick(time + 1).isEmpty)
    }
  }

  @Test func turboKeepsItsScheduleWhileAnotherBindingIsDown() throws {
    let body = TurboControl(
      at: point(0.5, 0.5), bindings: [.key(Keys.e), .controller(.a)], tapsPerSecond: 10)
    var rig = try Rig([Control(id: "turbo", label: "Turbo", kind: .turbo(body))])
    #expect(rig.send(.keyDown(Keys.e), at: 0).phases == [.down])
    #expect(rig.send(.controller(ControllerState(buttons: [.a])), at: 0.02).isEmpty)
    #expect(rig.tick(0.05).phases == [.up])
    #expect(rig.send(.keysUp([Keys.e]), at: 0.1).phases == [.down])
    #expect(rig.tick(0.15).phases == [.up])
    #expect(rig.send(.controller(ControllerState()), at: 0.2).isEmpty)
    #expect(!rig.engine.needsTicks)
  }

  @Test func wheelStepTapsAButtonBriefly() throws {
    var rig = try Rig([tapButton("next", 0.5, 0.1, .scroll(.down))])
    let down = rig.send(.scroll(dx: 0, dy: -1), at: 0)
    let held = rig.tick(0.02)
    let up = rig.tick(0.05)
    #expect(down.events == [.down(500, 50)])
    #expect(held.isEmpty)
    #expect(up.events == [.up(500, 50)])
  }

  @Test func wheelStepFlipsAToggle() throws {
    var rig = try Rig([toggle([.scroll(.up)])])
    let on = rig.send(.scroll(dx: 0, dy: 1))
    let off = rig.send(.scroll(dx: 0, dy: 1))
    #expect(on.phases == [.down])
    #expect(off.phases == [.up])
  }
}
