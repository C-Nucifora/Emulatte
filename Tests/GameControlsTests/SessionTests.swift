#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import EngineClient
@testable import GameControls
@testable import PlayerInput

/// Keeps what the engine would see: the set of contacts at each send.
@MainActor
private final class Recorder: ControlsSink {
  var down: [Int: Spot] = [:]
  var sent: [[Int: Spot]] = []

  func touchDown(contact id: Int, x: Double, y: Double) {
    #expect(down[id] == nil)
    down[id] = Spot(x, y)
  }

  func touchMove(contact id: Int, x: Double, y: Double) {
    #expect(down[id] != nil)
    down[id] = Spot(x, y)
  }

  func touchUp(contact id: Int, x: Double, y: Double) {
    #expect(down[id] != nil)
    down[id] = nil
  }

  func touchesDidChange() { sent.append(down) }
}

@MainActor
@Suite("Controls session")
struct SessionTests {
  private let sink = Recorder()

  private var controls: [Control] {
    [
      joystick(travelTime: 0, stick: nil),
      mouseLookControl,
      fireButton(),
      tapButton("jump", 0.8, 0.5, .key(Keys.space)),
      tapButton("wheel", 0.1, 0.1, .scroll(.up)),
    ]
  }

  private var mouseLookControl: Control {
    var look = mouseLook(stick: nil)
    look.setBindings([.key(48)], for: .main)
    return look
  }

  private func makeSession(_ controls: [Control]? = nil) throws -> ControlsSession {
    try ControlsSession(
      profile: ControlProfile(name: "n", controls: controls ?? self.controls), width: 1000,
      height: 500, sink: sink)
  }

  private func press(_ session: ControlsSession, _ code: UInt16, at time: Double = 0) -> Bool {
    session.handle(ControlsKeyEvent(code: code, isDown: true, time: time))
  }

  private func lift(_ session: ControlsSession, _ code: UInt16, at time: Double = 0) -> Bool {
    session.handle(ControlsKeyEvent(code: code, isDown: false, time: time))
  }

  private func pointer(
    _ session: ControlsSession, _ change: ControlsPointerEvent.Change, at time: Double = 0
  ) -> Bool {
    session.handle(ControlsPointerEvent(change, time: time))
  }

  @Test func instantJoystickStartsAtTheCenterAfterFocusReturns() throws {
    let session = try makeSession([joystick(travelTime: 0)])
    #expect(press(session, Keys.w))
    session.focusLost()
    #expect(press(session, Keys.d))
    #expect(lift(session, Keys.d))
    let center = [2: Spot(0.2, 0.5)]
    #expect(sink.sent == [center, [2: Spot(0.2, 0.3)], [:], center, [2: Spot(0.3, 0.5)], [:]])
  }

  @Test func releasingADiagonalTogetherLiftsWithoutTurning() throws {
    var stick = joystick(travelTime: 0, stick: nil)
    stick.setBindings([.controller(.dpadUp)], for: .up)
    stick.setBindings([.controller(.dpadRight)], for: .right)
    let session = try makeSession([stick])
    _ = session.handle(ControllerState(buttons: [.dpadUp, .dpadRight]), at: 0)
    let diagonal = try #require(sink.down[2])
    #expect(diagonal.x > 0.2 && diagonal.y < 0.5)

    sink.sent = []
    _ = session.handle(ControllerState(), at: 0.1)
    #expect(sink.sent == [[:]])
  }

  @Test func missedReleasesLiftADiagonalWithoutTurning() throws {
    let session = try makeSession([joystick(travelTime: 0, stick: nil)])
    var order = KeyOrder()
    for code in [Keys.w, Keys.d] {
      let event = ControlsKeyEvent(code: code, isDown: true, time: 0)
      _ = order.route(event, to: session, typing: .off)
    }
    let diagonal = try #require(sink.down[2])
    #expect(diagonal.x > 0.2 && diagonal.y < 0.5)
    sink.sent = []
    order.releaseMissedKeys([Keys.d, Keys.w], in: session, at: 0.1)
    #expect(sink.sent == [[:]])
  }

  @Test func missedReleasesCancelTurboBeforeAnotherTap() throws {
    let turbo = TurboControl(at: point(0.5, 0.5), bindings: [.key(Keys.e)], tapsPerSecond: 10)
    let session = try makeSession([
      tapButton("jump", 0.8, 0.5, .key(Keys.a)),
      Control(id: "t", label: "Turbo", kind: .turbo(turbo)),
    ])
    var order = KeyOrder()
    for code in [Keys.a, Keys.e] {
      let event = ControlsKeyEvent(code: code, isDown: true, time: 0)
      _ = order.route(event, to: session, typing: .off)
    }
    session.tick(at: 0.05)
    #expect(sink.down == [2: Spot(0.8, 0.5)])
    sink.sent = []
    order.releaseMissedKeys([Keys.a, Keys.e], in: session, at: 0.1)
    #expect(sink.sent == [[:]])
    #expect(!session.needsTicks)
  }

  @Test func switchingDirectionsInOneReportKeepsTheSameTouch() throws {
    var stick = joystick(travelTime: 0, stick: nil)
    stick.setBindings([.controller(.dpadUp)], for: .up)
    stick.setBindings([.trigger(.right)], for: .right)
    let session = try makeSession([stick])
    _ = session.handle(ControllerState(buttons: [.dpadUp]), at: 0)
    sink.sent = []
    _ = session.handle(ControllerState(rightTrigger: 1), at: 0.1)
    _ = session.handle(ControllerState(buttons: [.dpadUp]), at: 0.2)
    #expect(sink.sent == [[2: Spot(0.3, 0.5)], [2: Spot(0.2, 0.3)]])
  }

  @Test func sendsTheLastSwipePositionBeforeLifting() throws {
    let steps = [MacroStep.swipe(from: point(0, 0), to: point(1, 1), duration: 0.01)]
    let control = Control(
      id: "drag", label: "Drag", kind: .macro(MacroControl(bindings: [.key(Keys.r)], steps: steps)))
    let session = try makeSession([control])
    #expect(press(session, Keys.r))
    session.tick(at: 0.02)
    #expect(sink.sent == [[2: Spot(0, 0)], [2: Spot(1, 1)], [:]])
  }

  private func repeatedTap(count: Int) throws -> ControlsSession {
    let body = MacroControl(
      bindings: [.key(Keys.r)], steps: [.tap(at: point(0, 0), duration: 0.1)], repeatCount: count)
    return try makeSession([Control(id: "a", label: "Tap", kind: .macro(body))])
  }

  @Test(arguments: [1, 2, 999])
  func onlySingleRunsQueueOneReplay(_ count: Int) throws {
    let session = try repeatedTap(count: count)
    for _ in 0..<3 {
      #expect(press(session, Keys.r))
      #expect(lift(session, Keys.r))
    }
    let runs = count == 1 ? 2 : count
    for run in 1...runs {
      if count == 1 {
        #expect(session.repeatingMacros.isEmpty)
      } else {
        #expect(session.repeatingMacros == [.init(label: "Tap", repeatsLeft: count - run)])
        if run == count {
          // A press in the final run must not add another sequence either.
          #expect(press(session, Keys.r))
          #expect(lift(session, Keys.r))
        }
      }
      session.tick(at: Double(run) / 10)
    }
    #expect(session.repeatingMacros.isEmpty)
    #expect(!session.needsTicks)
    #expect(sink.sent.count == runs * 2)
  }

  enum Stop: CaseIterable { case toggleKey, lostFocus, editor, appClosed, androidStopped }

  @Test(arguments: Stop.allCases)
  func stopsRepeatingPlayback(_ reason: Stop) throws {
    let session = try repeatedTap(count: 3)
    #expect(press(session, Keys.r))
    #expect(lift(session, Keys.r))
    #expect(press(session, Keys.r))
    session.tick(at: 0.1)
    #expect(session.repeatingMacros.first?.repeatsLeft == 1)
    switch reason {
    case .toggleKey: #expect(press(session, session.toggleKey))
    case .lostFocus:
      session.focusLost()
    case .editor:
      session.focusLost()
      #expect(sink.down.isEmpty)
      // Saving the editor loads the profile again.
      try session.load(session.profile)
    case .appClosed:
      session.close()
    case .androidStopped:
      // The display loses its connection before the window closes.
      session.focusLost()
      session.tick(at: 1)
      #expect(sink.down.isEmpty)
      session.close()
    }
    #expect(session.repeatingMacros.isEmpty)
    #expect(!session.needsTicks)
    #expect(sink.down.isEmpty)
    session.setEnabled(true)
    session.tick(at: 100)
    #expect(sink.sent.count == 4)
  }

  @Test func newMacroStartsImmediatelyAfterRestoringMapping() throws {
    let loop = MacroControl(
      bindings: [.key(19)], steps: [.tap(at: point(0.25, 0.5), duration: 1.5)], repeatCount: 9)
    let pace = MacroControl(
      bindings: [.key(20)],
      steps: [
        .tap(at: point(0.25, 0.25), duration: 0.05), .wait(duration: 6),
        .tap(at: point(0.75, 0.75), duration: 0.05),
      ], speed: .quadruple)
    let session = try makeSession([
      Control(id: "loop", label: "Loop", kind: .macro(loop)),
      Control(id: "pace", label: "Pace", kind: .macro(pace)),
    ])
    #expect(press(session, 19))
    #expect(lift(session, 19))
    session.tick(at: 1.5)
    #expect(press(session, session.toggleKey, at: 1.6))
    #expect(lift(session, session.toggleKey, at: 1.6))
    #expect(!session.isEnabled && sink.down.isEmpty)
    session.focusLost()
    #expect(press(session, session.toggleKey, at: 2))
    #expect(lift(session, session.toggleKey, at: 2))
    #expect(press(session, 20, at: 2))
    #expect(lift(session, 20, at: 2))
    #expect(sink.down == [2: Spot(0.25, 0.25)])
    session.tick(at: 2.0125)
    #expect(sink.down.isEmpty)
    session.tick(at: 3.5125)
    #expect(sink.down == [2: Spot(0.75, 0.75)])
    session.tick(at: 3.525)
    #expect(sink.down.isEmpty && !session.needsTicks)
    #expect(sink.sent.count == 8)
  }

  @Test func stopKeyDuringAWaitCancelsTheNextGesture() throws {
    let body = MacroControl(
      bindings: [.key(Keys.r)], steps: [.wait(duration: 1), .tap(at: point(0, 0), duration: 0.1)],
      repeatCount: 999)
    let session = try makeSession([Control(id: "a", label: "Wait", kind: .macro(body))])
    #expect(press(session, Keys.r))
    #expect(session.repeatingMacros.first?.repeatsLeft == 998)
    #expect(press(session, session.toggleKey, at: 0.5))
    #expect(!session.needsTicks)
    session.tick(at: 2)
    #expect(sink.sent.isEmpty)
  }

  @Test func fastestGesturesKeepSeparateFramesAndShortWaitsScale() throws {
    let body = MacroControl(
      bindings: [.key(Keys.r)],
      steps: [
        .tap(at: point(0, 0), duration: 0.02), .wait(duration: 0.02),
        .swipe(from: point(0, 0), to: point(1, 1), duration: 0.01),
      ], speed: .quadruple)
    let session = try makeSession([Control(id: "a", label: "Fast", kind: .macro(body))])
    #expect(press(session, Keys.r))
    session.tick(at: 0.009)
    #expect(sink.sent.count == 1)
    session.tick(at: 0.010)
    session.tick(at: 0.014)
    #expect(sink.sent.count == 2)
    session.tick(at: 0.015)
    #expect(sink.sent.count == 3)
    session.tick(at: 0.024)
    #expect(!sink.down.isEmpty)
    session.tick(at: 0.025)
    #expect(sink.sent.suffix(2) == [[2: Spot(1, 1)], [:]])
    #expect(!session.needsTicks)
  }

  @Test func sendsFractionsOfTheDisplay() throws {
    let session = try makeSession()
    #expect(press(session, Keys.space))
    #expect(sink.sent == [[2: Spot(0.8, 0.5)]])
    #expect(lift(session, Keys.space))
    #expect(sink.down.isEmpty)
    #expect(sink.sent.count == 2)
  }

  @Test func leavesUnboundKeysToTheWindow() throws {
    let session = try makeSession()
    #expect(!press(session, Keys.r))
    #expect(!lift(session, Keys.r))
    #expect(sink.sent.isEmpty)
  }

  @Test func takesRepeatsOfBoundKeysOnly() throws {
    let session = try makeSession()
    func repeats(_ code: UInt16) -> Bool {
      session.handle(ControlsKeyEvent(code: code, isDown: true, isRepeat: true, time: 0))
    }
    // A repeat never starts a touch.
    #expect(repeats(Keys.space))
    #expect(!repeats(Keys.r))
    #expect(sink.sent.isEmpty)
  }

  @Test func toggleKeyTurnsTheMappingOffAndOn() throws {
    let session = try makeSession()
    _ = press(session, Keys.space)
    _ = press(session, 48)
    #expect(session.isPointerCaptured)

    #expect(press(session, 50))
    #expect(!session.isEnabled && !session.isPointerCaptured)
    #expect(sink.down.isEmpty)
    #expect(lift(session, 50))

    #expect(!press(session, Keys.space))
    #expect(!pointer(session, .buttonDown(.left)))
    #expect(!pointer(session, .buttonUp(.left)))
    #expect(!pointer(session, .scrolled(dx: 0, dy: 1, isPrecise: false)))
    #expect(!pointer(session, .moved(dx: 5, dy: 5)))
    #expect(sink.down.isEmpty)

    #expect(press(session, 50))
    #expect(session.isEnabled)
    #expect(press(session, Keys.space))
  }

  @Test func toggleKeyTypesWhenThereAreNoControls() throws {
    let session = try makeSession([])
    #expect(!press(session, 50))
    #expect(session.isEnabled)
  }

  @Test func escapeFreesThePointerAndIsOtherwiseAKey() throws {
    let session = try makeSession()
    #expect(!press(session, 53))
    #expect(!lift(session, 53))
    _ = press(session, 48)
    _ = pointer(session, .buttonDown(.left))
    #expect(sink.down.count == 1)
    #expect(press(session, 53))
    #expect(!session.isPointerCaptured)
    #expect(sink.down.isEmpty)
    #expect(lift(session, 53))
  }

  @Test func clicksReachTheWindowUntilThePointerIsCaptured() throws {
    let session = try makeSession()
    #expect(!pointer(session, .buttonDown(.left)))
    #expect(!pointer(session, .moved(dx: 1, dy: 1)))
    // Capturing does not strand the finger the window has down.
    _ = press(session, 48)
    #expect(!pointer(session, .buttonUp(.left)))

    #expect(pointer(session, .buttonDown(.left)))
    #expect(sink.down.values.contains(Spot(0.9, 0.8)))
    #expect(pointer(session, .buttonUp(.left)))
    #expect(pointer(session, .buttonDown(.middle)))
    #expect(pointer(session, .buttonUp(.middle)))
    #expect(pointer(session, .moved(dx: 20, dy: 0)))
  }

  @Test func scrollingCountsStepsByDevice() throws {
    let session = try makeSession()
    // A small wheel notch still counts.
    #expect(pointer(session, .scrolled(dx: 0, dy: 0.1, isPrecise: false)))
    #expect(sink.sent.last == [2: Spot(0.1, 0.1)])
    session.tick(at: 1)
    #expect(sink.down.isEmpty)

    let before = sink.sent.count
    #expect(pointer(session, .scrolled(dx: 0, dy: 30, isPrecise: true), at: 2))
    #expect(sink.sent.count == before)
    #expect(pointer(session, .scrolled(dx: 0, dy: 10, isPrecise: true), at: 2))
    #expect(sink.down.count == 1)
  }

  @Test func losingFocusLiftsEverything() throws {
    let session = try makeSession()
    _ = press(session, Keys.w)
    _ = press(session, Keys.space)
    _ = press(session, 48)
    _ = pointer(session, .buttonDown(.left))
    #expect(sink.down.count == 3)
    session.focusLost()
    #expect(sink.down.isEmpty)
    #expect(sink.sent.last == [:])
    #expect(!session.isPointerCaptured && !session.needsTicks)
    #expect(session.heldKeys.isEmpty)
    // The mapping stays on.
    #expect(session.isEnabled)
  }

  @Test func disablingAndChangingTheProfileLiftEverything() throws {
    let session = try makeSession()
    _ = press(session, Keys.space)
    session.setEnabled(false)
    #expect(sink.sent.last == [:])
    session.setEnabled(true)
    _ = press(session, Keys.space)
    #expect(sink.down.count == 1)
    try session.load(ControlProfile(name: "other"))
    #expect(sink.sent.last == [:])
    #expect(!press(session, Keys.space))
  }

  @Test func reloadAndResizeForgetTheLastStickPosition() throws {
    let session = try makeSession([joystick(travelTime: 0, stick: .left)])
    let deflected = ControllerState(leftX: 1)
    #expect(session.handle(deflected, at: 0))
    #expect(!sink.down.isEmpty)
    try session.load(session.profile)
    session.tick(at: 1)
    #expect(sink.down.isEmpty)
    #expect(session.handle(deflected, at: 2))
    #expect(!sink.down.isEmpty)
    session.setDisplaySize(width: 500, height: 1000)
    session.tick(at: 3)
    #expect(sink.down.isEmpty)
  }

  @Test func aMissingDisplayCannotKeepOrTakeTheCursor() throws {
    let session = try makeSession()
    _ = press(session, 48)
    _ = lift(session, 48)
    #expect(session.isPointerCaptured)
    session.setDisplaySize(width: 0, height: 0)
    #expect(!session.isPointerCaptured)
    _ = press(session, 48)
    #expect(!session.isPointerCaptured)
  }

  @Test func anInvalidProfileChangesNothing() throws {
    let session = try makeSession()
    _ = press(session, Keys.space)
    let bad = ControlProfile(name: "bad", controls: [tapButton("x", 2, 0)])
    #expect(throws: ProfileError.self) { try session.load(bad) }
    #expect(sink.down.count == 1)
    #expect(session.profile.name == "n")
  }

  @Test func aNewDisplaySizeLiftsAtTheOldPositions() throws {
    let session = try makeSession()
    _ = press(session, Keys.space)
    session.setDisplaySize(width: 0, height: 0)
    #expect(sink.sent.last == [:])
    #expect(press(session, 48))
    session.setDisplaySize(width: 2000, height: 1000)
    _ = lift(session, Keys.space)
    _ = press(session, Keys.space)
    #expect(sink.sent.last == [2: Spot(0.8, 0.5)])
  }

  @Test(arguments: [false, true])
  func mappedTapMatchesItsHandleAfterRotation(landscape: Bool) throws {
    let session = try makeSession([tapButton("jump", 0.25, 0.75, .key(Keys.space))])
    let size = landscape ? CGSize(width: 1200, height: 840) : CGSize(width: 840, height: 1200)
    session.setDisplaySize(width: size.height, height: size.width)
    #expect(press(session, Keys.space))

    // The long side fits 840 points. At 180 points the tap falls exactly
    // halfway between engine steps 7021 and 7022. The bars are 26 points wide.
    let bounds = landscape ? CGSize(width: 840, height: 640) : CGSize(width: 640, height: 840)
    let handle = landscape ? CGPoint(x: 180, y: 173) : CGPoint(x: 173, y: 660)
    let spot = landscape ? point(3.0 / 14, 0.75) : point(0.25, 3.0 / 14)
    session.setDisplaySize(width: size.width, height: size.height)
    let jump = tapButton("jump", spot.x, spot.y, .key(Keys.space))
    try session.load(ControlProfile(name: "Turned", controls: [jump]))
    _ = lift(session, Keys.space)
    #expect(sink.sent == [[2: Spot(0.25, 0.75)], [:]])
    #expect(press(session, Keys.space))

    let mapping = TouchMapping(source: size, bounds: CGRect(origin: .zero, size: bounds))
    let direct = try #require(mapping.contact(id: 2, at: handle))
    let tap = try #require(sink.down[2])
    let mapped = TouchContact(id: 2, x: tap.x, y: tap.y)
    let expected = try EngineCommand.touch(display: 3, contacts: [direct]).encoded()
    let actual = try EngineCommand.touch(display: 3, contacts: [mapped]).encoded()
    #expect(actual == expected)
  }

  @Test func commandReleasesHeldKeysAndPassesThrough() throws {
    let session = try makeSession()
    _ = press(session, Keys.space)
    #expect(!press(session, 55))
    #expect(sink.down.isEmpty)
    let shortcut = ControlsKeyEvent(code: Keys.space, isDown: true, hasCommand: true, time: 0)
    #expect(!session.handle(shortcut))
    let cycle = ControlsKeyEvent(code: 50, isDown: true, hasCommand: true, time: 0)
    #expect(!session.handle(cycle))
    #expect(session.isEnabled)
  }

  @Test func commandReleasesADiagonalWithoutTurningOrLiftingTheTrigger() throws {
    let session = try makeSession()
    _ = press(session, Keys.w)
    _ = press(session, Keys.d)
    _ = session.handle(ControllerState(rightTrigger: 1), at: 0)
    sink.sent = []
    #expect(!press(session, 55))
    #expect(sink.sent == [[3: Spot(0.9, 0.8)]])
  }

  @Test(arguments: [false, true])
  func losingFocusDuringADragLiftsThePointerBeforeTheChord(controller: Bool) throws {
    let session = try makeSession([
      joystick(travelTime: 0),
      tapButton("jump", 0.8, 0.5, .key(Keys.space), .controller(.a)),
    ])
    #expect(!pointer(session, .buttonDown(.left)))
    #expect(session.reservePointerContact())
    // The view includes its own finger in every set it sends to the engine.
    sink.touchDown(contact: 1, x: 0.2, y: 0.5)
    sink.touchMove(contact: 1, x: 0.4, y: 0.6)
    session.onPointerCancel = { [weak session, sink] in
      guard sink.down.removeValue(forKey: 1) != nil else { return }
      session?.releasePointerContact()
      sink.touchesDidChange()
    }
    if controller {
      #expect(session.handle(ControllerState(buttons: [.a], leftX: 1, leftY: -1), at: 0))
    } else {
      #expect(press(session, Keys.w))
      #expect(press(session, Keys.d))
      #expect(press(session, Keys.space))
    }
    #expect(sink.down.count == 3)
    let chord = sink.down.filter { $0.key != 1 }
    sink.sent = []
    session.focusLost()
    session.focusLost()
    session.tick(at: 1)
    #expect(sink.sent == [chord, [:]])
    #expect(sink.down.isEmpty)
  }

  @Test func losingFocusCancelsAClickStillWaitingForText() throws {
    let session = try makeSession()
    var gate = KeyGate()
    gate.sent(1)
    #expect(!pointer(session, .buttonDown(.left)))
    gate.add(.touch(.down(TouchContact(id: 1, x: 0.4, y: 0.6))))
    #expect(!pointer(session, .buttonUp(.left)))
    gate.add(.touch(.up))
    #expect(gate.hasTouches)
    // Neither the button nor a reservation tells the session about this click.
    session.onPointerCancel = { gate.discardTouches() }
    session.focusLost()
    gate.applied(through: 1)
    #expect(!gate.hasTouches)
  }

  @Test func liftingThePointerBeforeFocusLossDoesNotStartAMacroStep() throws {
    let body = MacroControl(
      bindings: [.key(Keys.r)], steps: [.wait(duration: 0), .tap(at: point(0, 0), duration: 1)])
    let session = try makeSession([Control(id: "a", label: "Tap", kind: .macro(body))])
    #expect(session.reservePointerContact())
    #expect(press(session, Keys.r))
    session.releasePointerContact()
    session.focusLost()
    session.tick(at: 1)
    #expect(sink.sent.isEmpty)
  }

  @Test func aWaitingStickCannotTakeThePointersContact() throws {
    let buttons = (0..<10).map {
      tapButton("b\($0)", Double($0) / 20, 0.5, .key(UInt16(100 + $0)))
    }
    let session = try makeSession(buttons + [joystick()])
    for code in 100..<110 { _ = press(session, UInt16(code)) }
    _ = press(session, Keys.w)
    _ = lift(session, 100)
    #expect(session.reservePointerContact())
    session.tick(at: 0.1)
    #expect(session.contactCount == 9)
    session.releasePointerContact()
    session.tick(at: 0.2)
    #expect(session.contactCount == 10)
  }

  @Test func keepsOneContactForTheWindow() throws {
    let buttons = (0..<12).map {
      tapButton("b\($0)", Double($0) / 20, 0.5, .key(UInt16(100 + $0)))
    }
    let session = try makeSession(buttons)
    #expect(session.reservePointerContact())
    for code in 100..<112 { _ = press(session, UInt16(code)) }
    #expect(session.contactCount == 9)
    session.releasePointerContact()
    _ = lift(session, 111)
    _ = press(session, 111)
    #expect(session.contactCount == 10)
    #expect(!session.reservePointerContact())
  }

  @Test func turningOffKeepsTheWindowsReservation() throws {
    let buttons = (0..<12).map {
      tapButton("b\($0)", Double($0) / 20, 0.5, .key(UInt16(100 + $0)))
    }
    let session = try makeSession(buttons)
    #expect(session.reservePointerContact())
    session.setEnabled(false)
    session.setEnabled(true)
    for code in 100..<112 { _ = press(session, UInt16(code)) }
    #expect(session.contactCount == 9)
  }

  @Test func sendsBetweenALiftAndALaterTouch() throws {
    // A pinch that runs out of room lifts both fingers and starts again.
    let session = try makeSession([pinchControl()])
    _ = pointer(session, .magnified(0.01, phase: .began))
    sink.sent = []
    _ = pointer(session, .magnified(5, phase: .changed))
    let restarts = zip(sink.sent, sink.sent.dropFirst()).filter { $0.isEmpty && !$1.isEmpty }
    #expect(!restarts.isEmpty)
  }

  @Test func tellsTheHostAboutChanges() throws {
    let session = try makeSession()
    var captures: [Bool] = []
    session.onChange = { captures.append(session.isPointerCaptured) }
    _ = press(session, 48)
    session.releasePointerCapture()
    #expect(captures == [true, false])
  }

  @Test func losingFocusReleasesThePointerWithoutAnotherDisplayTick() throws {
    let session = try makeSession()
    var held = false
    session.onChange = { [weak session] in held = session?.isPointerCaptured == true }
    _ = press(session, 48)
    #expect(held)
    session.focusLost()
    #expect(!held)
    // Losing the Space and then the key window must not recapture it.
    session.focusLost()
    #expect(!held && !session.needsTicks && session.heldKeys.isEmpty)
  }

  @Test func ticksWhileSomethingMoves() throws {
    let session = try makeSession([joystick(travelTime: 0.1, stick: nil)])
    _ = press(session, Keys.d)
    #expect(session.needsTicks)
    session.tick(at: 1)
    #expect(!session.needsTicks)
    #expect(sink.down == [2: Spot(0.3, 0.5)])
  }

  @Test func aControllerWorksOnlyWhileEnabled() throws {
    let session = try makeSession([tapButton("a", 0.5, 0.5, .controller(.a))])
    #expect(session.usesController)
    let pressed = ControllerState(buttons: [.a])
    #expect(session.handle(pressed, at: 0))
    #expect(sink.down.count == 1)
    session.setEnabled(false)
    #expect(!session.usesController)
    #expect(!session.handle(pressed, at: 0))
    #expect(sink.down.isEmpty)
  }

  @Test(arguments: [true, false])
  func disablingControlsKeepsTheSticksLiveAcrossReconnect(reconnectFirst: Bool) throws {
    let session = try makeSession([joystick(travelTime: 0)])
    var pad = GamepadReport()
    var guest: [GamepadReport] = []
    let routing = GamepadRouting(
      mappedTriggerRelease: ControlEngine.triggerRelease,
      redirect: { report in
        session.handle(ControllerState(leftX: Double(report.leftX)), at: 0)
      }, post: { guest.append($0) })
    session.onControllerReset = { [weak routing] in
      routing?.reset(holding: pad, mappedTriggerRelease: $0)
    }

    routing.select(pad)
    pad.leftX = 1
    routing.send(pad)
    #expect(sink.down.count == 1)
    pad = GamepadReport()
    routing.send(pad)  // Disconnect.
    #expect(sink.down.isEmpty)

    if !reconnectFirst { session.setEnabled(false) }
    pad.leftX = 1
    pad.rightY = -0.5
    let sticks = pad
    pad.buttons = [.a]
    pad.hatY = 1
    pad.leftTrigger = 1
    routing.select(pad)
    if reconnectFirst { session.setEnabled(false) }

    #expect(sink.down.isEmpty)
    #expect(guest == [GamepadReport(), sticks])
    routing.send(GamepadReport())
    routing.send(pad)
    #expect(guest.last == pad)
  }

  @Test func aHeldStickDoesNotTouchTheNextWindow() throws {
    let first = try makeSession([joystick(travelTime: 0)])
    let second = try makeSession([joystick(travelTime: 0)])
    func routing(_ session: ControlsSession) -> GamepadRouting {
      GamepadRouting(
        mappedTriggerRelease: ControlEngine.triggerRelease,
        redirect: { report in
          session.handle(
            ControllerState(leftX: Double(report.leftX), leftY: Double(report.leftY)), at: 0)
        }, post: { #expect($0 == GamepadReport()) })
    }
    let old = routing(first)
    var pad = GamepadReport()
    old.select(pad)
    pad.leftX = 1
    old.send(pad)
    #expect(sink.down.count == 1)
    first.focusLost()
    old.send(GamepadReport())
    #expect(sink.down.isEmpty)
    sink.sent = []

    let current = routing(second)
    current.select(pad)
    pad.rightX = 1
    current.send(pad)
    #expect(sink.sent.isEmpty)
    pad.leftY = 0.5
    current.send(pad)
    #expect(sink.down.count == 1)
    current.send(GamepadReport())
    #expect(sink.down.isEmpty)
  }

  @Test(arguments: [true, false])
  func switchingControllerOwnersDoesNotTransferPresses(backtick: Bool) throws {
    let toggleA = ButtonControl(at: point(0.5, 0.5), bindings: [.controller(.a)])
    let session = try makeSession([
      Control(id: "a", label: "A", kind: .toggle(toggleA)),
      tapButton("fire", 0.8, 0.5, .trigger(.left)),
    ])
    session.setEnabled(false)
    var guest: [GamepadReport] = []
    var pad = GamepadReport()
    let routing = GamepadRouting(
      mappedTriggerRelease: nil,
      redirect: { report in
        guard session.usesController else { return false }
        let state = ControllerState(
          buttons: report.buttons.contains(.a) ? [.a] : [], leftTrigger: Double(report.leftTrigger))
        return session.handle(state, at: 0)
      }, post: { guest.append($0) })
    session.onControllerReset = { [weak routing] in
      routing?.reset(holding: pad, mappedTriggerRelease: $0)
    }
    func toggle() {
      if backtick {
        #expect(press(session, session.toggleKey))
        #expect(lift(session, session.toggleKey))
      } else {
        session.toggleEnabled()
      }
    }
    routing.select(pad)
    pad.buttons = [.a]
    pad.leftTrigger = 1
    routing.send(pad)
    toggle()
    #expect(guest == [GamepadReport(), pad, GamepadReport()])
    pad.leftX = 0.5
    pad.leftTrigger = 0.4
    routing.send(pad)
    pad.leftTrigger = 1
    routing.send(pad)
    #expect(sink.sent.isEmpty)

    pad.leftTrigger = 0.2
    routing.send(pad)
    pad.leftTrigger = 1
    routing.send(pad)
    #expect(sink.down.count == 1)
    pad.buttons = []
    routing.send(pad)
    pad.buttons = [.a]
    routing.send(pad)
    #expect(sink.down.count == 2)
    toggle()
    #expect(sink.down.isEmpty)
    pad.leftX = 1
    routing.send(pad)
    var expected = GamepadReport()
    expected.leftX = 1
    #expect(guest.last == expected)
    routing.send(GamepadReport())
    routing.send(pad)
    #expect(guest.last == pad)

    // A layout with no controller bindings never takes it away from Android.
    try session.load(ControlProfile(name: "Keys", controls: [tapButton("a", 0.5, 0.5, .key(0))]))
    toggle()
    #expect(guest.last == pad)
  }

  enum Reset: CaseIterable { case focus, resize, layout }

  @Test(arguments: Reset.allCases)
  func holdingAThroughActivationOrResetCannotStartAMacro(_ reset: Reset) throws {
    let macro = MacroControl(
      bindings: [.controller(.a)], steps: [.tap(at: point(0.5, 0.5), duration: 1)])
    let session = try makeSession([Control(id: "a", label: "A", kind: .macro(macro))])
    var pad = GamepadReport()
    pad.buttons = [.a]
    let routing = GamepadRouting(
      mappedTriggerRelease: ControlEngine.triggerRelease,
      redirect: { report in
        session.handle(ControllerState(buttons: report.buttons.contains(.a) ? [.a] : []), at: 0)
      }, post: { #expect($0 == GamepadReport()) })
    session.onControllerReset = { [weak routing] in
      routing?.reset(holding: pad, mappedTriggerRelease: $0)
    }
    routing.select(pad)
    pad.rightX = 0.5
    routing.send(pad)
    #expect(sink.sent.isEmpty)
    routing.send(GamepadReport())
    routing.send(pad)
    #expect(session.isPlayingMacro)
    session.setDisplaySize(width: 1000, height: 500)
    #expect(session.isPlayingMacro)
    switch reset {
    case .focus: session.focusLost()
    case .resize: session.setDisplaySize(width: 500, height: 1000)
    case .layout: try session.load(session.profile)
    }
    pad.rightX = 1
    routing.send(pad)
    #expect(!session.isPlayingMacro)
    #expect(sink.down.isEmpty)
    routing.send(GamepadReport())
    routing.send(pad)
    #expect(session.isPlayingMacro)
  }
}
