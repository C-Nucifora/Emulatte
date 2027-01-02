import Foundation

// The behaviour that moves fingers: timers, joystick, mouse-look, pinch and
// macros.

struct Vector: Equatable, Sendable {
  var x: Double
  var y: Double

  static let zero = Vector(x: 0, y: 0)

  var length: Double { hypot(x, y) }

  static func + (a: Vector, b: Vector) -> Vector { Vector(x: a.x + b.x, y: a.y + b.y) }
  static func - (a: Vector, b: Vector) -> Vector { Vector(x: a.x - b.x, y: a.y - b.y) }
  static func * (a: Vector, scale: Double) -> Vector { Vector(x: a.x * scale, y: a.y * scale) }
}

/// What a binding does within its control.
enum Role: Equatable, Sendable {
  case main
  case up, down, left, right
  case zoomIn, zoomOut, clockwise, counterclockwise
}

struct Claim: Equatable, Sendable {
  var index: Int
  var role: Role
}

struct Playback: Sendable {
  var steps: [MacroStep]
  var index = 0
  var started: Double
  let speed: MacroSpeed
  let runCount: Int
  var repeatsLeft: Int
  /// A single run can queue one replay.
  var runsAgain = false
}

struct ControlState: Sendable {
  var finger: Int?
  /// The other finger of a pinch.
  var secondFinger: Int?
  /// The finger of a swipe, a macro or a wheel tap.
  var playbackFinger: Int?
  var playback: Playback?
  /// When a turbo button next lifts or presses.
  var nextFlip: Double?
  /// When the finger last moved with time.
  var moved = 0.0
  var isMoving = false
  var isStickEngaged = false
  /// Pinch: each finger's distance from the center, and the angle of the first.
  var spread = 0.0
  var angle = 0.0
}

extension ControlEngine {
  /// The longest step that held keys and sticks move for, so that a stalled
  /// host does not make them jump.
  static let longestStep = 0.1
  /// The most pointer travel used from one event, in points.
  static let longestPointerDelta = 4000.0
  private static let tolerance = 1e-9

  // Before a release, move existing fingers through the elapsed time. Wait
  // for the new input state before starting a gesture, macro step or turbo tap.
  mutating func advanceHeldControls(before input: GameInput? = nil) -> [(Int, TurboControl)] {
    var waiting: [(Int, TurboControl)] = []
    for index in states.indices {
      if case .turbo(let body) = profile.controls[index].kind {
        if states[index].finger != nil {
          updateTurbo(index, body)
        } else if let due = states[index].nextFlip, now >= due - Self.tolerance {
          waiting.append((index, body))
        }
      } else if states[index].finger != nil {
        // A controller report resolves capture before advancing the look stick.
        if case .controller = input, case .mouseLook = profile.controls[index].kind { continue }
        updateGesture(index)
      }
    }
    return waiting
  }

  mutating func updateGesture(_ index: Int, recenter: Bool = true) {
    switch profile.controls[index].kind {
    case .joystick(let body): updateJoystick(index, body)
    case .mouseLook(let body): updateStickLook(index, body, recenter: recenter)
    case .pinchRotate(let body): updatePinch(index, body)
    default: break
    }
  }

  mutating func updateTurbo(_ index: Int, _ body: TurboControl) {
    guard let due = states[index].nextFlip, now >= due - Self.tolerance else { return }
    flip(index, at: body.at)
    let half = 0.5 / body.tapsPerSecond
    // After a gap, carry on from here instead of catching up in a burst.
    states[index].nextFlip = due + half > now ? due + half : now + half
  }

  // MARK: - Sticks

  /// How far a controller stick is pushed past its dead zone, at most 1 long.
  private func deflection(
    of side: ControllerSide, deadZone: Double, in state: ControllerState? = nil
  ) -> Vector? {
    let controller = state ?? self.controller
    let stick =
      side == .left
      ? Vector(x: controller.leftX, y: controller.leftY)
      : Vector(x: controller.rightX, y: controller.rightY)
    let length = stick.length
    guard length.isFinite, length > deadZone else { return nil }
    return stick * ((min(length, 1) - deadZone) / (1 - deadZone) / length)
  }

  mutating func updateJoystick(_ index: Int, _ body: JoystickControl) {
    let up = isHeld(.up, of: index)
    let down = isHeld(.down, of: index)
    let left = isHeld(.left, of: index)
    let right = isHeld(.right, of: index)
    var push: Vector
    if up || down || left || right {
      push = Vector(x: (right ? 1 : 0) - (left ? 1 : 0), y: (down ? 1 : 0) - (up ? 1 : 0))
      // A diagonal reaches the same circle as one key.
      if push.length > 1 { push = push * (1 / push.length) }
    } else if let side = body.stick, let stick = deflection(of: side, deadZone: body.deadZone) {
      push = stick
    } else {
      liftFinger(index)
      states[index].isMoving = false
      return
    }

    let stick = body.fitted(aspect: height > 0 ? width / height : 1)
    let center = pixels(stick.center)
    let radius = stick.radius * height
    let goal = center + push * radius
    if states[index].finger == nil {
      // Games place the stick where the touch starts, so start at the center.
      states[index].finger = self.down(at: center)
      states[index].moved = now
    }
    guard let id = states[index].finger, let from = contacts[id]?.pixels else {
      // Every contact is taken. Try again on the next tick.
      states[index].isMoving = width > 0
      return
    }
    let step =
      body.travelTime > 0
      ? radius * (now - states[index].moved) / body.travelTime : Double.infinity
    states[index].moved = now
    let way = goal - from
    if way.length <= step + Self.tolerance {
      move(id, to: goal)
    } else if step > 0 {
      move(id, to: from + way * (step / way.length))
    }
    // Match the contact clamp for rounding at the edge.
    let reached = Vector(
      x: min(max(goal.x, 0), width), y: min(max(goal.y, 0), height))
    states[index].isMoving = contacts[id]?.pixels != reached
  }

  // MARK: - Mouse-look

  mutating func look(dx: Double, dy: Double) -> Bool {
    guard isMouseLookCaptured, let index = mouseLookIndex,
      case .mouseLook(let body) = profile.controls[index].kind
    else { return false }
    var travel = Vector(x: dx, y: dy)
    let length = travel.length
    guard length.isFinite else { return true }
    if length > Self.longestPointerDelta {
      travel = travel * (Self.longestPointerDelta / length)
    }
    drag(index, body, by: travel * (body.sensitivity * height / 1000))
    return true
  }

  func lookStick(at index: Int, in state: ControllerState) -> Vector? {
    guard case .mouseLook(let body) = profile.controls[index].kind, let side = body.stick else {
      return nil
    }
    return deflection(of: side, deadZone: body.deadZone, in: state)
  }

  private mutating func updateStickLook(_ index: Int, _ body: MouseLookControl, recenter: Bool) {
    guard let stick = lookStick(at: index, in: controller) else {
      states[index].isMoving = false
      if states[index].isStickEngaged {
        states[index].isStickEngaged = false
        // A captured mouse keeps the finger.
        if !isMouseLookCaptured { liftFinger(index) }
      }
      return
    }
    states[index].isMoving = true
    // A blocked stick has no finger to drag. Start timing when it gets one.
    if !states[index].isStickEngaged || states[index].finger == nil {
      states[index].isStickEngaged = true
      states[index].moved = now
      if states[index].finger == nil {
        states[index].finger = down(at: center(of: body.region))
      }
      return
    }
    let seconds = min(now - states[index].moved, Self.longestStep)
    states[index].moved = now
    drag(index, body, by: stick * (body.stickSpeed * height * seconds), recenter: recenter)
  }

  private func center(of region: ControlRegion) -> Vector {
    Vector(
      x: (region.x + region.width / 2) * width, y: (region.y + region.height / 2) * height)
  }

  /// Moves the look finger. At the edge of the region it lifts, returns to the
  /// middle and carries on, so no travel is lost.
  private mutating func drag(
    _ index: Int, _ body: MouseLookControl, by travel: Vector, recenter: Bool = true
  ) {
    var rest = travel
    if body.invertY { rest.y = -rest.y }
    let low = Vector(x: body.region.x * width, y: body.region.y * height)
    let high = Vector(
      x: min(body.region.x + body.region.width, 1) * width,
      y: min(body.region.y + body.region.height, 1) * height)

    while rest.length > Self.tolerance {
      if states[index].finger == nil {
        states[index].finger = down(at: center(of: body.region))
      }
      guard let id = states[index].finger, let from = contacts[id]?.pixels else { return }
      // The share of the travel that fits inside the region.
      var share = 1.0
      if rest.x > 0 { share = min(share, (high.x - from.x) / rest.x) }
      if rest.x < 0 { share = min(share, (low.x - from.x) / rest.x) }
      if rest.y > 0 { share = min(share, (high.y - from.y) / rest.y) }
      if rest.y < 0 { share = min(share, (low.y - from.y) / rest.y) }
      share = max(share, 0)
      move(id, to: from + rest * share)
      if share >= 1 || !recenter { return }
      rest = rest * (1 - share)
      liftFinger(index)
    }
  }

  // MARK: - Pinch and rotate

  private var trackpadIndex: Int? {
    profile.controls.firstIndex { control in
      if case .pinchRotate(let body) = control.kind { body.trackpad } else { false }
    }
  }

  mutating func trackpadGesture(
    magnification: Double, degrees: Double, phase: GesturePhase, isRotation: Bool
  ) -> Bool {
    guard let index = trackpadIndex, case .pinchRotate(let body) = profile.controls[index].kind
    else { return false }
    // An ending without a gesture in progress must not start one.
    let wasActive = isRotation ? isRotating : isMagnifying
    let isActive = phase != .ended
    if isRotation { isRotating = isActive } else { isMagnifying = isActive }

    let factor = magnification.isFinite ? min(max(1 + magnification, 0.1), 10) : 1
    // Screen angles grow clockwise. AppKit's grow the other way.
    let turn = degrees.isFinite ? -min(max(degrees, -360), 360) * .pi / 180 : 0
    if (factor != 1 || turn != 0) && (isActive || wasActive) {
      pinch(index, body, factor: factor, turn: turn)
    }
    if !isActive { updatePinch(index, body) }
    return true
  }

  /// Applies held zoom and rotate bindings, and lifts the fingers once neither
  /// they nor a trackpad gesture holds them.
  mutating func updatePinch(_ index: Int, _ body: PinchRotateControl) {
    let zoomIn = isHeld(.zoomIn, of: index)
    let zoomOut = isHeld(.zoomOut, of: index)
    let clockwise = isHeld(.clockwise, of: index)
    let counterclockwise = isHeld(.counterclockwise, of: index)
    guard zoomIn || zoomOut || clockwise || counterclockwise else {
      states[index].isMoving = false
      states[index].moved = now
      if index != trackpadIndex || !(isMagnifying || isRotating) {
        liftPinch(index)
        // The next gesture starts level.
        states[index].angle = 0
      }
      return
    }
    let zoom: Double = (zoomIn ? 1 : 0) - (zoomOut ? 1 : 0)
    let spin: Double = (clockwise ? 1 : 0) - (counterclockwise ? 1 : 0)
    states[index].isMoving = zoom != 0 || spin != 0
    if states[index].finger == nil {
      guard seat(index, body, zoom: zoom) else { return }
      states[index].moved = now
      return
    }
    let seconds = min(now - states[index].moved, Self.longestStep)
    states[index].moved = now
    pinch(
      index, body, factor: pow(2, zoom * body.zoomSpeed * seconds),
      turn: spin * body.rotationSpeed * .pi / 180 * seconds)
  }

  /// The nearest and farthest a finger gets from the center, in pixels.
  private func spreadRange(of body: PinchRotateControl) -> ClosedRange<Double> {
    let center = pixels(body.center)
    let room = min(center.x, width - center.x, center.y, height - center.y)
    let far = max(min(body.radius * height, room), 1)
    return far * 0.3...far
  }

  /// Puts both fingers down, with room to move the way the zoom is going.
  private mutating func seat(_ index: Int, _ body: PinchRotateControl, zoom: Double) -> Bool {
    // One finger alone would be a drag, so it takes two free contacts.
    guard width > 0, freeContacts >= 2 else { return false }
    let range = spreadRange(of: body)
    let spread =
      zoom > 0 ? range.lowerBound : zoom < 0 ? range.upperBound : range.upperBound * 0.65
    states[index].spread = spread
    let (first, second) = pinchPoints(index, body)
    states[index].finger = down(at: first)
    states[index].secondFinger = down(at: second)
    return true
  }

  private func pinchPoints(_ index: Int, _ body: PinchRotateControl) -> (Vector, Vector) {
    let center = pixels(body.center)
    let state = states[index]
    let arm = Vector(x: cos(state.angle), y: sin(state.angle)) * state.spread
    return (center + arm, center - arm)
  }

  private mutating func placePinch(_ index: Int, _ body: PinchRotateControl) {
    let (first, second) = pinchPoints(index, body)
    move(states[index].finger, to: first)
    move(states[index].secondFinger, to: second)
  }

  private mutating func liftPinch(_ index: Int) {
    liftFinger(index)
    lift(states[index].secondFinger)
    states[index].secondFinger = nil
  }

  private mutating func pinch(
    _ index: Int, _ body: PinchRotateControl, factor: Double, turn: Double
  ) {
    if states[index].finger == nil {
      guard seat(index, body, zoom: factor == 1 ? 0 : factor > 1 ? 1 : -1) else { return }
    }
    // Small arcs, so a fast rotation is still seen as one.
    let arcs = max(1, Int((abs(turn) / (.pi / 6)).rounded(.up)))
    for _ in 0..<arcs {
      states[index].angle += turn / Double(arcs)
      placePinch(index, body)
    }

    let range = spreadRange(of: body)
    var rest = factor
    while true {
      let wanted = states[index].spread * rest
      let limit: Double
      let restart: Double
      if wanted > range.upperBound * (1 + Self.tolerance) {
        (limit, restart) = (range.upperBound, range.lowerBound)
      } else if wanted < range.lowerBound * (1 - Self.tolerance) {
        (limit, restart) = (range.lowerBound, range.upperBound)
      } else {
        states[index].spread = wanted
        placePinch(index, body)
        return
      }
      // Out of room: finish this stroke, then start another.
      rest = wanted / limit
      states[index].spread = limit
      placePinch(index, body)
      liftPinch(index)
      states[index].spread = restart
      let (first, second) = pinchPoints(index, body)
      states[index].finger = down(at: first)
      states[index].secondFinger = down(at: second)
    }
  }

  // MARK: - Swipes and macros

  func steps(for body: SwipeControl) -> [MacroStep] {
    let radians = body.angle * .pi / 180
    let length = body.distance * height
    let end = ControlPoint(
      x: body.from.x + cos(radians) * length / max(width, 1),
      y: body.from.y + sin(radians) * length / max(height, 1))
    return [.swipe(from: body.from, to: end, duration: body.duration)]
  }

  mutating func play(
    _ steps: [MacroStep], on index: Int, count: Int = 1, speed: MacroSpeed = .normal
  ) {
    guard width > 0, !steps.isEmpty else { return }
    if states[index].playback != nil {
      if count == 1 { states[index].playback?.runsAgain = true }
      return
    }
    states[index].playback = Playback(
      steps: steps, started: now, speed: speed, runCount: count, repeatsLeft: count - 1)
    beginStep(index)
  }

  private mutating func beginStep(_ index: Int) {
    guard let playback = states[index].playback else { return }
    switch playback.steps[playback.index] {
    case .tap(let point, _): states[index].playbackFinger = tap(at: point)
    case .swipe(let from, _, _): states[index].playbackFinger = down(at: pixels(from))
    case .wait: break
    }
  }

  /// Lift every finishing finger before a waiting step tries to use its contact.
  mutating func updatePlaybacks(_ indices: some Sequence<Int>) {
    var ready: [Int] = []
    for index in indices where advanceStep(index) { ready.append(index) }
    for index in ready { beginStep(index) }
  }

  /// Finish at most one step so the guest can see each one. Return true when
  /// the next step should start in this report.
  private mutating func advanceStep(_ index: Int) -> Bool {
    guard var playback = states[index].playback else { return false }
    let step = playback.steps[playback.index]
    let duration: Double =
      switch step {
      case .tap(_, let duration), .swipe(_, _, let duration):
        max(ControlLimits.stepDuration.lowerBound, duration / playback.speed.rawValue)
      case .wait(let duration):
        duration / playback.speed.rawValue
      }
    let elapsed = now - playback.started
    let isDone = elapsed >= duration - Self.tolerance
    if case .swipe(let from, let to, _) = step {
      let share = isDone ? 1 : elapsed / duration
      let start = pixels(from)
      move(states[index].playbackFinger, to: start + (pixels(to) - start) * share)
    }
    guard isDone else { return false }
    lift(states[index].playbackFinger)
    states[index].playbackFinger = nil

    playback.index += 1
    if playback.index == playback.steps.count {
      if playback.repeatsLeft > 0 {
        playback.repeatsLeft -= 1
      } else if playback.runsAgain {
        playback.runsAgain = false
      } else {
        states[index].playback = nil
        return false
      }
      playback.index = 0
    }
    playback.started = now
    states[index].playback = playback
    return true
  }
}
