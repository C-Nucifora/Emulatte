import Foundation

// Wiring this library into the app
//
// Keep one `ControlEngine` per display window, on the main actor.
//
// Calls
//   `load(profile)` when a window opens, when the editor saves, and with an
//   empty profile when game controls are switched off.
//   `setDisplaySize(width:height:)` whenever `InputView.sourceSize` changes,
//   including to zero.
//   `handle(input, at:)` for every event, with a monotonic time in seconds,
//   such as `NSEvent.timestamp` or `ProcessInfo.systemUptime`. Use one source.
//   While `needsTicks` is true, call `handle(.tick, at:)` once per display
//   refresh. Turbo, macros, swipes, joystick travel, held zoom or rotate keys
//   and stick look only move on calls.
//
// Applying the result
//   Apply `updates` in order to a set of contacts and send the set as
//   `EngineCommand.touch`, dividing x by the width and y by the height. Send
//   the set again between an `up` and a later `down`; consecutive moves may
//   share one command. `touch` replaces every contact on the display, so each
//   command also carries the pointer finger when it is down.
//   The engine uses contact ids 2 to 11 and leaves 1 for the pointer finger.
//   This replaces `InputView.touchBindings`, whose ids would collide. Before
//   putting the pointer down, check that `contactCount` is below 10, then send
//   `.reserveContacts(1)`, and `.reserveContacts(0)` after lifting it.
//   When `consumed` is false, treat the event as today: type the key, or move
//   the pointer finger. While `isMouseLookCaptured`, drop unused clicks.
//
// Feeding it
//   Keys: `NSEvent.keyCode`. Skip repeats and Command shortcuts. Modifiers
//   arrive as `flagsChanged`; send their key codes as down and up to bind them.
//   AppKit drops key ups while Command is held and during menu tracking, so
//   keep `InputView`'s release check and send `.keyUp` for what it finds.
//   Pointer: `deltaX` and `deltaY` while `isMouseLookCaptured`. The host hides
//   and locks the cursor while that is true, and should offer Escape to call
//   `.setMouseCapture(false)`.
//   Scroll: `scrollingDeltaX` and `scrollingDeltaY`. Divide precise deltas by
//   40. Raise a wheel step smaller than one to one, keeping its sign.
//   Trackpad: `magnification` and `rotation` with their phases. Send a
//   cancelled gesture as `.ended`.
//   Controller: the whole state on every change, and `ControllerState()` on
//   disconnect. While `profile.usesController` is true, do not also forward
//   that controller to the guest.
//   Focus: `.focusLost` wherever `InputView.releaseInput()` runs.
//
// Editor changes
//   `TouchEditor` edits `[TouchBinding]`. It needs to edit a `ControlProfile`:
//   convert stored layouts with `ControlProfile(name:legacyData:)`, pick a
//   kind when placing a marker, capture mouse and controller inputs as well as
//   keys, and draw and resize the joystick circle, the mouse-look rectangle,
//   the swipe arrow and the pinch circle. Rates, sensitivity, inversion, dead
//   zone, travel time and macro steps need fields. Validate with `validate()`,
//   and import and export with `load(from:)` and `fileData()`.

public struct EngineResponse: Equatable, Sendable {
  /// Contact changes, in the order to send them.
  public var updates: [ContactUpdate]
  /// Whether a control used the input.
  public var consumed: Bool
  /// A new sensor sample, if one is due.
  public var motion: MotionReading?
}

/// Turns Mac input into touches for one display.
///
/// The engine is a value with no clock of its own. The same calls always give
/// the same updates.
public struct ControlEngine: Sendable {
  /// The guest tracks this many fingers per display.
  public static let contactLimit = 10
  static let contactIDs = 2..<12
  /// Seconds a tap started by a wheel step stays down.
  static let momentaryTap = 0.05
  /// A trigger presses at the first value and releases below the second.
  static let triggerPress = 0.5
  static let triggerRelease = 0.3

  public private(set) var profile = ControlProfile(name: "")
  public internal(set) var isMouseLookCaptured = false

  var width = 0.0
  var height = 0.0
  var now = 0.0
  var states: [ControlState] = []
  var motion = DeviceMotion()
  var mouseTiltIndex: Int?
  var mouseTilt = Vector.zero
  /// Which control each held input is driving.
  var claims: [InputBinding: Claim] = [:]
  var controller = ControllerState()
  var contacts: [Int: Vector] = [:]
  var output: [ContactUpdate] = []
  private var reserved = 0
  private var pulledTriggers: Set<ControllerSide> = []
  private var scrollTravel = Vector.zero
  var isMagnifying = false
  var isRotating = false

  public init() {}

  /// Contacts the engine has down.
  public var contactCount: Int { contacts.count }

  /// Whether anything changes with time alone.
  public var needsTicks: Bool {
    motion.needsTicks || states.contains { $0.playback != nil || $0.nextFlip != nil || $0.isMoving }
  }

  /// Lifts everything and replaces the profile. An invalid profile changes
  /// nothing.
  public mutating func load(_ profile: ControlProfile) throws(ProfileError) -> [ContactUpdate] {
    try profile.validate()
    output = []
    releaseAll()
    self.profile = profile
    states = Array(repeating: ControlState(), count: profile.controls.count)
    return output
  }

  /// Sets the display's size in pixels. A change lifts everything, because the
  /// same position now means another place. Nothing touches while it is zero.
  public mutating func setDisplaySize(width: Double, height: Double) -> [ContactUpdate] {
    let valid = width > 0 && height > 0 && width.isFinite && height.isFinite
    let size = valid ? (width, height) : (0, 0)
    guard size != (self.width, self.height) else { return [] }
    output = []
    releaseAll()
    (self.width, self.height) = size
    return output
  }

  /// Takes one input. Timers due by `time` run first.
  public mutating func handle(_ input: GameInput, at time: TimeInterval) -> EngineResponse {
    output = []
    if time.isFinite { now = max(now, time) }
    advance()
    let consumed = apply(input)
    return EngineResponse(updates: output, consumed: consumed, motion: motion.sample(at: now))
  }

  private mutating func apply(_ input: GameInput) -> Bool {
    switch input {
    case .keyDown(let code): return press(.key(code))
    case .keyUp(let code): return release(.key(code))
    case .mouseDown(let button): return press(.mouse(button))
    case .mouseUp(let button): return release(.mouse(button))
    case .pointerDelta(let dx, let dy):
      return steer(dx: dx, dy: dy) || look(dx: dx, dy: dy)
    case .shake:
      motion.shake(ShakeControl(bindings: []), at: now)
      return true
    case .scroll(let dx, let dy):
      let vertical = scroll(\.y, by: dy, positive: .up, negative: .down)
      let horizontal = scroll(\.x, by: dx, positive: .left, negative: .right)
      return vertical || horizontal
    case .magnify(let change, let phase):
      return trackpadGesture(magnification: change, degrees: 0, phase: phase, isRotation: false)
    case .rotate(let degrees, let phase):
      return trackpadGesture(magnification: 0, degrees: degrees, phase: phase, isRotation: true)
    case .controller(let state):
      update(controller: state)
      return profile.usesController
    case .setMouseCapture(let isOn):
      if !isOn, mouseTiltIndex != nil {
        endMouseTilt()
        setCapture(false)
        return true
      }
      guard mouseLookIndex != nil else { return false }
      setCapture(isOn)
      return true
    case .reserveContacts(let count):
      reserved = min(max(count, 0), Self.contactLimit)
      return false
    case .focusLost:
      releaseAll()
      reserved = 0
      return false
    case .tick:
      return false
    }
  }

  private mutating func releaseAll() {
    for id in contacts.keys.sorted() { lift(id) }
    // A tick after a resize or a profile change must not replay an old stick.
    controller = ControllerState()
    pulledTriggers = []
    isMouseLookCaptured = false
    claims = [:]
    motion.reset()
    mouseTiltIndex = nil
    states = Array(repeating: ControlState(), count: profile.controls.count)
    scrollTravel = .zero
    isMagnifying = false
    isRotating = false
  }

  // MARK: - Contacts

  /// A new finger, or nil when there is no display or no free contact. An
  /// existing finger is never displaced.
  mutating func down(at point: Vector) -> Int? {
    guard width > 0, contacts.count + reserved < Self.contactLimit,
      let id = Self.contactIDs.first(where: { contacts[$0] == nil })
    else { return nil }
    let point = onDisplay(point)
    contacts[id] = point
    output.append(ContactUpdate(id: id, phase: .down, x: point.x, y: point.y))
    return id
  }

  var freeContacts: Int { Self.contactLimit - reserved - contacts.count }

  mutating func move(_ id: Int?, to point: Vector) {
    let point = onDisplay(point)
    guard let id, let old = contacts[id], old != point else { return }
    contacts[id] = point
    output.append(ContactUpdate(id: id, phase: .move, x: point.x, y: point.y))
  }

  mutating func lift(_ id: Int?) {
    guard let id, let point = contacts.removeValue(forKey: id) else { return }
    output.append(ContactUpdate(id: id, phase: .up, x: point.x, y: point.y))
  }

  mutating func liftFinger(_ index: Int) {
    lift(states[index].finger)
    states[index].finger = nil
  }

  private func onDisplay(_ point: Vector) -> Vector {
    Vector(x: min(max(point.x, 0), width), y: min(max(point.y, 0), height))
  }

  func pixels(_ point: ControlPoint) -> Vector {
    Vector(x: point.x * width, y: point.y * height)
  }

  // MARK: - Bindings

  /// The first control that binds an input now.
  private func owner(of binding: InputBinding) -> Claim? {
    for (index, control) in profile.controls.enumerated() {
      // Without capture the pointer belongs to the menus.
      if case .fire = control.kind, case .mouse = binding, !isMouseLookCaptured { continue }
      if let role = Self.role(of: binding, in: control.kind) {
        return Claim(index: index, role: role)
      }
    }
    return nil
  }

  private static func role(of binding: InputBinding, in kind: ControlKind) -> Role? {
    func match(_ choices: [(Role, [InputBinding])]) -> Role? {
      choices.first { $0.1.contains(binding) }?.0
    }
    switch kind {
    case .tap(let body), .toggle(let body), .fire(let body):
      return match([(.main, body.bindings)])
    case .turbo(let body): return match([(.main, body.bindings)])
    case .swipe(let body): return match([(.main, body.bindings)])
    case .tilt(let body):
      return match([
        (.left, body.left), (.right, body.right), (.up, body.forward), (.down, body.back),
        (.main, body.mouse),
      ])
    case .shake(let body): return match([(.main, body.bindings)])
    case .macro(let body): return match([(.main, body.bindings)])
    case .mouseLook(let body): return match([(.main, body.toggle)])
    case .joystick(let body):
      return match([(.up, body.up), (.down, body.down), (.left, body.left), (.right, body.right)])
    case .pinchRotate(let body):
      return match([
        (.zoomIn, body.zoomIn), (.zoomOut, body.zoomOut),
        (.clockwise, body.rotateClockwise), (.counterclockwise, body.rotateCounterclockwise),
      ])
    }
  }

  func isHeld(_ role: Role, of index: Int) -> Bool {
    claims.values.contains(Claim(index: index, role: role))
  }

  private mutating func press(_ binding: InputBinding) -> Bool {
    // A repeat of an input that is already down changes nothing.
    if claims[binding] != nil { return true }
    guard let claim = owner(of: binding) else { return false }
    let index = claim.index
    let wasHeld = isHeld(claim.role, of: index)
    claims[binding] = claim
    switch profile.controls[index].kind {
    case .tap(let body), .fire(let body):
      if states[index].finger == nil { states[index].finger = down(at: pixels(body.at)) }
    case .tilt(let body):
      if claim.role == .main {
        if !wasHeld { beginMouseTilt(index) }
      } else {
        updateTilt(index, body)
      }
    case .shake(let body):
      if !wasHeld { motion.shake(body, at: now) }
    case .toggle(let body):
      if !wasHeld { flip(index, at: body.at) }
    case .turbo(let body):
      if !wasHeld {
        flip(index, at: body.at)
        states[index].nextFlip = now + 0.5 / body.tapsPerSecond
      }
    case .joystick(let body): updateJoystick(index, body)
    case .mouseLook:
      if !wasHeld { setCapture(!isMouseLookCaptured) }
    case .swipe(let body):
      if !wasHeld { play(steps(for: body), on: index) }
    case .macro(let body):
      if !wasHeld { play(body.steps, on: index) }
    case .pinchRotate(let body): updatePinch(index, body)
    }
    return true
  }

  private mutating func release(_ binding: InputBinding) -> Bool {
    guard let claim = claims.removeValue(forKey: binding) else { return false }
    let index = claim.index
    let isStillHeld = isHeld(claim.role, of: index)
    switch profile.controls[index].kind {
    case .tap, .fire:
      if !isStillHeld { liftFinger(index) }
    case .turbo:
      if !isStillHeld {
        liftFinger(index)
        states[index].nextFlip = nil
      }
    case .joystick(let body): updateJoystick(index, body)
    case .pinchRotate(let body): updatePinch(index, body)
    case .tilt(let body):
      if claim.role == .main {
        if !isStillHeld { endMouseTilt() }
      } else {
        updateTilt(index, body)
      }
    case .toggle, .mouseLook, .swipe, .macro, .shake: break
    }
    return true
  }

  mutating func flip(_ index: Int, at point: ControlPoint) {
    if states[index].finger == nil {
      states[index].finger = down(at: pixels(point))
    } else {
      liftFinger(index)
    }
  }

  /// An input that cannot be held, which is a wheel step.
  private mutating func momentary(_ binding: InputBinding) {
    guard let index = owner(of: binding)?.index else { return }
    switch profile.controls[index].kind {
    case .tap(let body), .fire(let body):
      play([.tap(at: body.at, duration: Self.momentaryTap)], on: index)
    case .turbo(let body):
      play([.tap(at: body.at, duration: Self.momentaryTap)], on: index)
    case .toggle(let body): flip(index, at: body.at)
    case .swipe(let body): play(steps(for: body), on: index)
    case .macro(let body): play(body.steps, on: index)
    case .mouseLook: setCapture(!isMouseLookCaptured)
    case .shake(let body): motion.shake(body, at: now)
    case .joystick, .pinchRotate, .tilt: break
    }
  }

  private mutating func scroll(
    _ axis: WritableKeyPath<Vector, Double>, by delta: Double,
    positive: ScrollDirection, negative: ScrollDirection
  ) -> Bool {
    guard delta.isFinite, delta != 0 else { return false }
    let binding = InputBinding.scroll(delta > 0 ? positive : negative)
    guard owner(of: binding) != nil else {
      scrollTravel[keyPath: axis] = 0
      return false
    }
    var travel = scrollTravel[keyPath: axis]
    if travel * delta < 0 { travel = 0 }
    travel += delta
    let isStep = abs(travel) >= 1
    // One event starts at most one gesture, however far it scrolled.
    if isStep { travel = travel.truncatingRemainder(dividingBy: 1) }
    scrollTravel[keyPath: axis] = travel
    if isStep { momentary(binding) }
    return true
  }

  // MARK: - Capture and controller

  var mouseLookIndex: Int? {
    profile.controls.firstIndex { control in
      if case .mouseLook = control.kind { true } else { false }
    }
  }

  private mutating func setCapture(_ isOn: Bool) {
    guard !isOn || width > 0 else { return }
    guard let index = mouseLookIndex, isOn != isMouseLookCaptured else { return }
    isMouseLookCaptured = isOn
    guard !isOn else { return }
    liftFinger(index)
    states[index].isStickEngaged = false
    let fired = claims.filter { binding, claim in
      guard case .mouse = binding, case .fire = profile.controls[claim.index].kind else {
        return false
      }
      return true
    }
    // In profile order, so the same calls give the same updates.
    for (binding, _) in fired.sorted(by: { $0.value.index < $1.value.index }) {
      _ = release(binding)
    }
  }

  private mutating func update(controller state: ControllerState) {
    let old = controller
    controller = state
    // Releases first, so their contacts are free for the presses.
    for button in ControllerButton.allCases
    where old.buttons.contains(button) && !state.buttons.contains(button) {
      _ = release(.controller(button))
    }
    var pressedTriggers: [ControllerSide] = []
    for side in ControllerSide.allCases {
      let value = side == .left ? state.leftTrigger : state.rightTrigger
      if pulledTriggers.contains(side) {
        if !(value >= Self.triggerRelease) {
          pulledTriggers.remove(side)
          _ = release(.trigger(side))
        }
      } else if value >= Self.triggerPress {
        pulledTriggers.insert(side)
        pressedTriggers.append(side)
      }
    }
    for button in ControllerButton.allCases
    where state.buttons.contains(button) && !old.buttons.contains(button) {
      _ = press(.controller(button))
    }
    for side in pressedTriggers { _ = press(.trigger(side)) }
    // The sticks.
    advance()
  }
}
