import Testing

@testable import GameControls

/// Keeps the contacts the engine would have down.
@MainActor
private final class Fingers: ControlsSink {
  var down: [Int: Spot] = [:]

  func touchDown(contact id: Int, x: Double, y: Double) { down[id] = Spot(x, y) }
  func touchMove(contact id: Int, x: Double, y: Double) { down[id] = Spot(x, y) }
  func touchUp(contact id: Int, x: Double, y: Double) { down[id] = nil }
  func touchesDidChange() {}
}

/// Swift Testing cannot call a mutating method inside `#expect`.
@MainActor
private final class Window {
  private var order = KeyOrder()
  let session: ControlsSession
  /// What the window's text input is doing.
  var typing = KeyOrder.Typing.off

  init(_ session: ControlsSession) { self.session = session }

  var usedKeys: Set<UInt16> { order.usedKeys }

  /// True when the controls used the event. False leaves it to typing.
  func press(_ code: UInt16, isRepeat: Bool = false, hasCommand: Bool = false) -> Bool {
    let event = ControlsKeyEvent(
      code: code, isDown: true, isRepeat: isRepeat, hasCommand: hasCommand, time: 0)
    return order.route(event, to: session, typing: typing)
  }

  func lift(_ code: UInt16) -> Bool {
    order.route(
      ControlsKeyEvent(code: code, isDown: false, time: 0), to: session, typing: typing)
  }

  func missed(_ codes: [UInt16]) {
    order.releaseMissedKeys(codes, in: session, at: 0)
  }

  func reset() { order.reset() }
}

@MainActor
@Suite("Key order between game controls and typing")
struct KeyOrderTests {
  private static let tab: UInt16 = 48
  private static let command: UInt16 = 55
  private let fingers = Fingers()

  private func makeWindow(_ controls: [Control]? = nil) throws -> Window {
    var look = mouseLook(stick: nil)
    look.setBindings([.key(Self.tab)], for: .main)
    let profile = ControlProfile(
      name: "n",
      controls: controls ?? [
        joystick(travelTime: 0, stick: nil), look,
        tapButton("jump", 0.8, 0.5, .key(Keys.space)),
      ])
    return Window(try ControlsSession(profile: profile, width: 1000, height: 500, sink: fingers))
  }

  @Test func withoutAnEditorTheControlsComeFirst() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.space))
    #expect(fingers.down.count == 1)
    #expect(window.lift(Keys.space))
    #expect(fingers.down.isEmpty)
    // A key the profile does not bind is left for typing and raw keys.
    #expect(!window.press(Keys.r))
    #expect(!window.lift(Keys.r))
    #expect(window.usedKeys.isEmpty)
  }

  @Test(arguments: [KeyOrder.Typing.off, .editing, .composing])
  func stopKeyCancelsPlaybackWithoutTyping(_ typing: KeyOrder.Typing) throws {
    let body = MacroControl(
      bindings: [.key(Keys.r)], steps: [.tap(at: point(0, 0), duration: 0.01)], repeatCount: 999)
    let window = try makeWindow([Control(id: "a", label: "Tap", kind: .macro(body))])
    #expect(window.press(Keys.r))
    #expect(window.lift(Keys.r))
    #expect(fingers.down.count == 1)
    window.typing = typing
    let stop = window.session.toggleKey
    // True makes the window drop the event before the text input sees it.
    #expect(window.press(stop))
    #expect(window.press(stop, isRepeat: true))
    #expect(window.lift(stop))
    #expect(!window.session.isEnabled)
    #expect(!window.session.needsTicks)
    #expect(fingers.down.isEmpty)
    window.session.tick(at: 1)
    #expect(fingers.down.isEmpty)
    if typing != .off {
      #expect(!window.press(stop))
      #expect(!window.lift(stop))
    }
  }

  @Test(arguments: [KeyOrder.Typing.editing, .composing])
  func keyAboveTabStillTypesDuringASwipe(_ typing: KeyOrder.Typing) throws {
    let swipe = SwipeControl(
      from: point(0.5, 0.5), angle: 90, distance: 0.2, duration: 5, bindings: [.key(Keys.r)])
    let window = try makeWindow([Control(id: "a", label: "Swipe", kind: .swipe(swipe))])
    #expect(window.press(Keys.r))
    #expect(window.lift(Keys.r))
    window.session.tick(at: 1)
    #expect(fingers.down.count == 1)
    window.typing = typing
    let key = window.session.toggleKey
    #expect(!window.press(key))
    #expect(!window.press(key, isRepeat: true))
    #expect(!window.lift(key))
    #expect(window.session.isEnabled)
    #expect(fingers.down.count == 1)
    window.session.tick(at: 5)
    #expect(fingers.down.isEmpty)
    #expect(!window.session.needsTicks)
  }

  @Test func anEditorTakesTheKeyboardFromTheControls() throws {
    let window = try makeWindow()
    window.typing = .editing
    // Bound keys, the key that switches the mapping and the mouse-look key all type.
    for code in [Keys.w, Keys.space, Keys.grave, Self.tab] {
      #expect(!window.press(code))
      #expect(!window.press(code, isRepeat: true))
      #expect(!window.lift(code))
    }
    #expect(fingers.down.isEmpty)
    #expect(window.session.isEnabled)
    #expect(!window.session.isPointerCaptured)

    // The mapping was never switched off, so it works again once the editor is gone.
    window.typing = .off
    #expect(window.press(Keys.space))
    #expect(fingers.down.count == 1)
  }

  @Test func aKeyHeldForTheControlsStaysWithThemWhileTyping() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.w))
    #expect(fingers.down.count == 1)

    window.typing = .editing
    // Its repeats must not be typed, and its release must lift the finger.
    #expect(window.press(Keys.w, isRepeat: true))
    #expect(!window.press(Keys.a))
    #expect(fingers.down.count == 1)
    #expect(window.lift(Keys.w))
    #expect(fingers.down.isEmpty)
    #expect(window.usedKeys.isEmpty)
    // Pressed again, it types like any other key.
    #expect(!window.press(Keys.w))
    #expect(!window.lift(Keys.w))
  }

  /// The key above Tab, or the Game menu, while a movement key is down.
  @Test func aHeldKeyIsNotTypedWhenTheMappingGoesOff() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.w))
    #expect(window.press(Keys.grave))
    #expect(window.lift(Keys.grave))
    #expect(fingers.down.isEmpty)
    // Otherwise Android would get W as a key from here on.
    #expect(window.press(Keys.w, isRepeat: true))
    #expect(!window.lift(Keys.w))
    #expect(!window.press(Keys.w))
    #expect(fingers.down.isEmpty)
  }

  @Test func aNewPressAfterAMissedReleaseIsTyped() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.w))
    // Something swallowed the release. Then a password field took input.
    window.typing = .editing
    #expect(!window.press(Keys.w))
    #expect(fingers.down.isEmpty)
    #expect(!window.press(Keys.w, isRepeat: true))
    #expect(!window.lift(Keys.w))
    #expect(window.usedKeys.isEmpty)
  }

  @Test func aGameModifierBelongsToTheGameOnlyUntilItLifts() throws {
    let control: UInt16 = 59
    let window = try makeWindow([tapButton("crouch", 0.8, 0.5, .key(control))])
    #expect(window.press(control))
    #expect(!window.press(Keys.r))
    #expect(window.usedKeys == [control])
    window.typing = .editing
    #expect(!window.press(Keys.a))
    #expect(window.usedKeys == [control])
    #expect(window.lift(control))
    #expect(window.usedKeys.isEmpty)
    #expect(!window.press(control))
    #expect(window.usedKeys.isEmpty)
  }

  @Test func onlyMissedKeysReturnToTyping() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.w))
    #expect(window.press(Keys.space))
    window.typing = .editing
    window.missed([Keys.space])
    #expect(window.usedKeys == [Keys.w])
    #expect(window.session.heldKeys == [Keys.w])
    #expect(!window.press(Keys.space, isRepeat: true))
    #expect(window.press(Keys.w, isRepeat: true))
    #expect(window.lift(Keys.w))
  }

  @Test func anEmptyPollDoesNotAdvanceTheSession() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.w))
    var changes = 0
    window.session.onChange = { changes += 1 }
    window.missed([])
    #expect(changes == 0)
    #expect(window.usedKeys == [Keys.w])
    #expect(window.session.heldKeys == [Keys.w])
  }

  @Test func aMissedToggleReleaseClearsTheSessionAndTheWindow() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.grave))
    #expect(!window.session.isEnabled)
    window.missed([Keys.grave])
    #expect(window.usedKeys.isEmpty)
    #expect(!window.lift(Keys.grave))
    #expect(!window.session.isEnabled)
  }

  @Test func theKeyboardIsNotAskedWhileSecureInputIsOn() {
    let held: Set<UInt16> = [Keys.w, Keys.a]
    #expect(
      KeyOrder.missedReleases(of: held, isSecureInputOn: false, isDown: { $0 == Keys.a })
        == [Keys.w])
    // macOS may answer that nothing is down. That must not lift a held key.
    #expect(
      KeyOrder.missedReleases(of: held, isSecureInputOn: true, isDown: { _ in false }).isEmpty)
  }

  @Test func aKeyThatWasTypedIsNotTakenWhenTheEditorGoes() throws {
    let window = try makeWindow()
    window.typing = .editing
    #expect(!window.press(Keys.w))
    window.typing = .off
    // The press went to typing, so its release does too.
    #expect(!window.lift(Keys.w))
    #expect(fingers.down.isEmpty)
  }

  @Test func escapeStillFreesACapturedPointer() throws {
    let window = try makeWindow()
    #expect(window.press(Self.tab))
    #expect(window.lift(Self.tab))
    #expect(window.session.isPointerCaptured)

    window.typing = .editing
    #expect(window.press(KeyOrder.escapeKey))
    #expect(!window.session.isPointerCaptured)
    #expect(window.lift(KeyOrder.escapeKey))
    // With the pointer free, Esc belongs to the editor.
    #expect(!window.press(KeyOrder.escapeKey))
    #expect(!window.lift(KeyOrder.escapeKey))
  }

  /// With Space bound, a Pinyin user still picks a candidate with it.
  @Test func aCompositionGetsEveryKey() throws {
    let window = try makeWindow()
    #expect(window.press(Self.tab))
    #expect(window.lift(Self.tab))
    #expect(window.press(Keys.w))
    window.typing = .composing
    for code in [Keys.space, Keys.a, Keys.grave, Self.tab, KeyOrder.escapeKey] {
      #expect(!window.press(code))
      #expect(!window.lift(code))
    }
    // Esc cancelled the open text. It did not free the pointer.
    #expect(window.session.isPointerCaptured)
    // The key held since before the composition still lifts its finger.
    #expect(window.press(Keys.w, isRepeat: true))
    #expect(window.lift(Keys.w))
    #expect(fingers.down.isEmpty)
  }

  @Test func commandLiftsHeldKeysWhileTyping() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.w))
    window.typing = .editing
    // AppKit sends no key up while Command is held. The controls never use the press.
    #expect(!window.press(Self.command, hasCommand: true))
    #expect(fingers.down.isEmpty)
    #expect(!window.press(Keys.a, hasCommand: true))
  }

  @Test func aSwitchedOffMappingLeavesEveryKeyButItsOwn() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.grave))
    #expect(window.lift(Keys.grave))
    #expect(!window.session.isEnabled)
    #expect(!window.press(Keys.space))
    // While typing, even that key is text. The mapping stays off.
    window.typing = .editing
    #expect(!window.press(Keys.grave))
    #expect(!window.session.isEnabled)
  }

  @Test func anEmptyProfileUsesNothing() throws {
    let window = try makeWindow([])
    for typing in [KeyOrder.Typing.off, .editing, .composing] {
      window.typing = typing
      for code in [Keys.w, Keys.grave, KeyOrder.escapeKey] {
        #expect(!window.press(code))
        #expect(!window.lift(code))
      }
    }
    #expect(window.usedKeys.isEmpty)
  }

  @Test func theViewsTwoAnswersNameTheState() {
    #expect(KeyOrder.Typing(isTypingText: false, isComposing: false) == .off)
    #expect(KeyOrder.Typing(isTypingText: true, isComposing: false) == .editing)
    #expect(KeyOrder.Typing(isTypingText: true, isComposing: true) == .composing)
    // Not a state the view reports. Without typing, the keys can play.
    #expect(KeyOrder.Typing(isTypingText: false, isComposing: true) == .off)
  }

  @Test func losingTheKeyboardForgetsHeldKeys() throws {
    let window = try makeWindow()
    #expect(window.press(Keys.w))
    window.session.focusLost()
    window.reset()
    #expect(window.usedKeys.isEmpty)
    #expect(fingers.down.isEmpty)
    window.typing = .editing
    #expect(!window.press(Keys.w, isRepeat: true))
  }
}
