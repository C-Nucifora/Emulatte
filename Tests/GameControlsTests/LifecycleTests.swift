import Testing

@testable import GameControls

@Suite("Release, limits and determinism")
struct LifecycleTests {
  private var buttons: [Control] {
    (0..<12).map {
      tapButton("b\($0)", Double($0) / 20, 0.5, .key(UInt16(100 + $0)))
    }
  }

  /// One of every kind that lifts by itself when its input is released.
  private var everything: [Control] {
    [
      joystick(), mouseLook(), fireButton(), pinchControl(),
      tapButton("jump", 0.8, 0.5, .key(Keys.space), .controller(.a)),
      Control(
        id: "turbo", label: "Turbo",
        kind: .turbo(TurboControl(at: point(0.7, 0.2), bindings: [.key(Keys.e)]))),
      Control(
        id: "swipe", label: "Swipe",
        kind: .swipe(
          SwipeControl(
            from: point(0.6, 0.6), angle: 90, distance: 0.3,
            bindings: [.scroll(.up), .controller(.b)]))),
      Control(
        id: "macro", label: "Macro",
        kind: .macro(
          MacroControl(
            bindings: [.key(Keys.r)],
            steps: [
              .tap(at: point(0.3, 0.3), duration: 0.05), .wait(duration: 0.05),
              .tap(at: point(0.4, 0.3), duration: 0.05),
            ]))),
    ]
  }

  private var toggle: Control {
    Control(
      id: "hold", label: "Hold",
      kind: .toggle(ButtonControl(at: point(0.1, 0.9), bindings: [.key(17)])))
  }

  private func startEverything(_ rig: inout Rig) {
    rig.send(.keyDown(17))
    rig.send(.keyDown(Keys.w), at: 0)
    rig.send(.setMouseCapture(true))
    rig.send(.pointerDelta(dx: 30, dy: 30))
    rig.send(.mouseDown(.left))
    rig.send(.keyDown(24))
    rig.send(.keyDown(Keys.space))
    rig.send(.keyDown(Keys.e))
    rig.send(.keyDown(Keys.r))
    rig.send(.scroll(dx: 0, dy: 1))
    rig.tick(0.02)
  }

  @Test func contactsRunOutAtTenWithoutDisplacingAny() throws {
    var rig = try Rig(buttons)
    for key in 100..<110 {
      let down = rig.send(.keyDown(UInt16(key)))
      #expect(down.phases == [.down])
    }
    let eleventh = rig.send(.keyDown(110))
    let twelfth = rig.send(.keyDown(111))
    #expect(eleventh.isEmpty)
    #expect(twelfth.isEmpty)
    #expect(Set(rig.fingers.keys) == Set(2..<12))
    // The press that found no room stays dead until it is pressed again.
    rig.send(.keyUp(100))
    #expect(rig.fingers.count == 9)
    rig.send(.keyUp(110))
    let retry = rig.send(.keyDown(110))
    #expect(retry.phases == [.down])
  }

  @Test func hostContactsCountTowardTheLimit() throws {
    var rig = try Rig(buttons)
    rig.send(.reserveContacts(1))
    for key in 100..<112 { rig.send(.keyDown(UInt16(key))) }
    #expect(rig.fingers.count == 9)
    rig.send(.reserveContacts(0))
    rig.send(.keyUp(111))
    rig.send(.keyDown(111))
    #expect(rig.fingers.count == 10)
  }

  @Test func heldJoystickTakesAContactWhenOneFrees() throws {
    var rig = try Rig(buttons + [joystick(travelTime: 0)])
    for key in 100..<110 { rig.send(.keyDown(UInt16(key))) }
    let blocked = rig.send(.keyDown(Keys.w))
    #expect(blocked.isEmpty)
    // Still waiting, so the host has to keep ticking.
    #expect(rig.engine.needsTicks)
    rig.send(.keyUp(100))
    let joined = rig.tick(1)
    #expect(joined.phases == [.down, .move])
  }

  @Test func releasingAWaitingJoystickDoesNotStartADrag() throws {
    var rig = try Rig(buttons + [joystick(travelTime: 0)])
    for key in 100..<110 { rig.send(.keyDown(UInt16(key))) }
    rig.send(.keyDown(Keys.w))
    rig.send(.keyUp(100))
    #expect(rig.send(.keyUp(Keys.w)).isEmpty)
  }

  @Test func pinchNeedsTwoFreeContacts() throws {
    var rig = try Rig(buttons + [pinchControl()])
    for key in 100..<109 { rig.send(.keyDown(UInt16(key))) }
    let gesture = rig.send(.magnify(0.3, phase: .began))
    let keys = rig.send(.keyDown(24))
    #expect(gesture.isEmpty)
    #expect(keys.isEmpty)
  }

  @Test func swipeWithoutAFreeContactEndsQuietly() throws {
    var rig = try Rig(
      buttons + [
        Control(
          id: "s", label: "s",
          kind: .swipe(
            SwipeControl(from: point(0.5, 0.5), angle: 0, distance: 0.2, bindings: [.key(1)])))
      ])
    for key in 100..<110 { rig.send(.keyDown(UInt16(key))) }
    var updates = rig.send(.keyDown(1))
    updates += rig.run(seconds: 1)
    #expect(updates.isEmpty)
    #expect(!rig.engine.needsTicks)
  }

  @Test func focusLossLiftsEverythingMidDrag() throws {
    var rig = try Rig(everything + [toggle])
    startEverything(&rig)
    #expect(rig.fingers.count == 10)

    let lifted = rig.send(.focusLost)
    #expect(lifted.count == 10)
    #expect(lifted.phases.allSatisfy { $0 == .up })
    #expect(rig.fingers.isEmpty)
    #expect(!rig.engine.isMouseLookCaptured)
    #expect(!rig.engine.needsTicks)

    var after = rig.run(seconds: 1)
    after += rig.send(.keyUp(Keys.w))
    after += rig.send(.mouseUp(.left))
    after += rig.send(.pointerDelta(dx: 10, dy: 0))
    after += rig.send(.magnify(0, phase: .ended))
    #expect(after.isEmpty)
  }

  @Test func profileChangeLiftsEverything() throws {
    var rig = try Rig(everything + [toggle])
    startEverything(&rig)
    let lifted = try rig.engine.load(ControlProfile(name: "Next"))
    rig.check(lifted)
    #expect(rig.fingers.isEmpty)
    #expect(!rig.engine.isMouseLookCaptured)
    #expect(!rig.engine.needsTicks)
    let used = rig.uses(.keyDown(Keys.space))
    #expect(!used)
  }

  @Test func invalidProfileChangesNothing() throws {
    var rig = try Rig(buttons)
    rig.send(.keyDown(100))
    let bad = ControlProfile(name: "Bad", controls: [tapButton("x", 2, 0, .key(1))])
    do {
      _ = try rig.engine.load(bad)
      Issue.record("loaded an invalid profile")
    } catch {}
    #expect(rig.engine.profile.name == "Test")
    #expect(rig.engine.contactCount == 1)
  }

  @Test func displayChangeLiftsAndNothingTouchesWithoutOne() throws {
    var rig = try Rig(buttons)
    rig.send(.keyDown(100))
    let same = rig.engine.setDisplaySize(width: Rig.width, height: Rig.height)
    #expect(same.isEmpty)
    let gone = rig.engine.setDisplaySize(width: 0, height: 0)
    rig.check(gone)
    #expect(gone.phases == [.up])
    let blind = rig.send(.keyDown(101))
    #expect(blind.isEmpty)
  }

  @Test func releasingEveryInputLeavesNothingDown() throws {
    var rig = try Rig(everything)
    var random = Generator(state: 7)
    let keys = [Keys.w, Keys.a, Keys.s, Keys.d, Keys.e, Keys.r, Keys.space, Keys.grave, 24, 27, 30, 33]
    let phases: [GesturePhase] = [.began, .changed, .ended]
    var time = 0.0
    for round in 0..<40 {
      for _ in 0..<100 {
        time += Double.random(in: 0...0.05, using: &random)
        let key = keys.randomElement(using: &random)!
        let amount = Double.random(in: -1...1, using: &random)
        let input: GameInput =
          switch Int.random(in: 0..<11, using: &random) {
          case 0: .keyDown(key)
          case 1: .keyUp(key)
          case 2: .mouseDown(.left)
          case 3: .mouseUp(.left)
          case 4: .pointerDelta(dx: amount * 900, dy: amount * -300)
          case 5: .scroll(dx: 0, dy: amount * 3)
          case 6: .magnify(amount, phase: phases.randomElement(using: &random)!)
          case 7: .rotate(degrees: amount * 90, phase: phases.randomElement(using: &random)!)
          case 8:
            .controller(
              ControllerState(
                buttons: amount > 0 ? [.a] : [.b], leftX: amount, leftY: -amount,
                rightX: amount * amount, rightTrigger: abs(amount)))
          case 9: .reserveContacts(amount > 0.5 ? 1 : 0)
          default: .tick
          }
        rig.send(input, at: time)
      }
      for key in keys { rig.send(.keyUp(key)) }
      rig.send(.mouseUp(.left))
      rig.send(.setMouseCapture(false))
      rig.send(.magnify(0, phase: .ended))
      rig.send(.rotate(degrees: 0, phase: .ended))
      rig.send(.controller(ControllerState()))
      rig.send(.reserveContacts(0))
      rig.run(seconds: 1)
      time = rig.time
      #expect(rig.fingers.isEmpty, "round \(round)")
      #expect(!rig.engine.needsTicks, "round \(round)")
    }
  }

  @Test func sameCallsGiveTheSameUpdates() throws {
    func play() throws -> [ContactUpdate] {
      var rig = try Rig(everything + [toggle])
      startEverything(&rig)
      var updates = rig.run(seconds: 0.5)
      updates += rig.send(.setMouseCapture(false))
      updates += rig.send(.focusLost)
      return updates
    }
    let first = try play()
    let second = try play()
    #expect(first == second)
    #expect(!first.isEmpty)
  }
}

/// A repeatable random source.
private struct Generator: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
