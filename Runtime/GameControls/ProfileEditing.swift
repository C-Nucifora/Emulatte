import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

// What an editor does to a profile, kept apart from its views so that it can be
// tested.

/// Control positions are fractions of this rectangle. The editor needs the
/// display dimensions alone to place them.
package struct ControlCanvas: Sendable {
  package let aspect: Double

  package init(displaySize: CGSize) {
    aspect = displaySize.width > 0 && displaySize.height > 0
      ? displaySize.width / displaySize.height : 16 / 9
  }

  package func fitted(in space: CGSize) -> CGSize {
    let width = max(0, min(space.width, space.height * aspect))
    return CGSize(width: width, height: width / aspect)
  }
}

/// The kinds of control, without their settings.
public enum ControlType: String, CaseIterable, Sendable {
  case tap, toggle, turbo, joystick, mouseLook, fire, swipe, pinchRotate, macro, tilt, shake
}

/// The ranges `ControlProfile.validate()` accepts. `ProfileEditingTests` holds
/// them to it.
public enum ControlLimits {
  public static let tapsPerSecond = 1.0...30
  public static let joystickRadius = 0.01...0.5
  public static let deadZone = 0.0...0.9
  public static let travelTime = 0.0...1
  public static let regionSide = 0.05...1
  public static let sensitivity = 0.05...20
  public static let stickSpeed = 0.05...10
  public static let swipeAngle = -360.0...360
  public static let swipeDistance = 0.01...2
  public static let swipeDuration = 0.01...5
  public static let pinchRadius = 0.02...0.5
  public static let zoomSpeed = 0.1...10
  public static let rotationSpeed = 1.0...720
  public static let stepDuration = 0.01...60
  public static let waitDuration = 0.0...60

  // How much one profile may hold. A person comes nowhere near these. They keep a
  // damaged or hostile file from stalling the window or the editor, which draws
  // every control and compares them all.
  public static let fileBytes = 1 << 20
  public static let controls = 256
  /// Over all the roles of one control.
  public static let bindings = 256
  public static let macroSteps = 1000
  public static let macroRuns = 1...999
  /// Characters in an id or a label.
  public static let textLength = 1000
}

/// One list of bindings in a control.
public enum BindingRole: String, Hashable, Sendable {
  case main
  case up, down, left, right
  case forward, back, mouseTilt
  case zoomIn, zoomOut, rotateClockwise, rotateCounterclockwise
}

/// Something on a control that can be dragged.
public enum ControlHandle: Hashable, Sendable {
  /// The whole control.
  case body
  /// The edge of a joystick or pinch circle.
  case radius
  /// The lower right corner of a mouse-look rectangle.
  case corner
  /// The far end of a swipe.
  case end
  /// The start of a macro's tap or swipe.
  case step(Int)
  /// The end of a macro's swipe.
  case stepEnd(Int)
}

extension Control {
  public var type: ControlType {
    switch kind {
    case .tap: .tap
    case .toggle: .toggle
    case .turbo: .turbo
    case .joystick: .joystick
    case .mouseLook: .mouseLook
    case .fire: .fire
    case .swipe: .swipe
    case .pinchRotate: .pinchRotate
    case .macro: .macro
    case .tilt: .tilt
    case .shake: .shake
    }
  }

  /// A new control of one type, placed at `point`.
  public static func make(_ type: ControlType, id: String, at point: ControlPoint) -> Control {
    let spot = ControlPoint(x: unit(point.x), y: unit(point.y))
    let button = ButtonControl(at: spot, bindings: [])
    let kind: ControlKind
    let label: String
    switch type {
    case .tap: (label, kind) = ("Tap", .tap(button))
    case .toggle: (label, kind) = ("Toggle", .toggle(button))
    case .turbo: (label, kind) = ("Turbo", .turbo(TurboControl(at: spot, bindings: [])))
    case .fire:
      (label, kind) = ("Fire", .fire(ButtonControl(at: spot, bindings: [.mouse(.left)])))
    case .joystick:
      // W, A, S and D.
      let body = JoystickControl(
        center: spot, radius: 0.12, up: [.key(13)], down: [.key(1)], left: [.key(0)],
        right: [.key(2)])
      (label, kind) = ("Move", .joystick(body))
    case .mouseLook:
      let region = ControlRegion(
        x: min(max(spot.x - 0.2, 0), 0.6), y: min(max(spot.y - 0.25, 0), 0.5), width: 0.4,
        height: 0.5)
      // Tab turns capture on and off.
      (label, kind) = ("Look", .mouseLook(MouseLookControl(region: region, toggle: [.key(48)])))
    case .swipe:
      let body = SwipeControl(from: spot, angle: 0, distance: 0.2, bindings: [])
      (label, kind) = ("Swipe", .swipe(body))
    case .pinchRotate:
      (label, kind) = ("Zoom", .pinchRotate(PinchRotateControl(center: spot, radius: 0.2)))
    case .tilt:
      (label, kind) = ("Tilt", .tilt(TiltControl()))
    case .shake:
      (label, kind) = ("Shake", .shake(ShakeControl(bindings: [])))
    case .macro:
      let body = MacroControl(bindings: [], steps: [.tap(at: spot, duration: 0.05)])
      (label, kind) = ("Macro", .macro(body))
    }
    return Control(id: id, label: label, kind: kind)
  }

  // MARK: - Bindings

  public var bindingRoles: [BindingRole] {
    switch kind {
    case .tap, .toggle, .turbo, .mouseLook, .fire, .swipe, .macro: [.main]
    case .tilt: [.left, .right, .forward, .back, .mouseTilt]
    case .shake: [.main]
    case .joystick: [.up, .down, .left, .right]
    case .pinchRotate: [.zoomIn, .zoomOut, .rotateClockwise, .rotateCounterclockwise]
    }
  }

  /// Whether a role's bindings are held, which rules out the scroll wheel.
  public var needsHeldBindings: Bool {
    switch kind {
    case .joystick, .pinchRotate, .tilt: true
    case .tap, .toggle, .turbo, .mouseLook, .fire, .swipe, .macro, .shake: false
    }
  }

  public func bindings(for role: BindingRole) -> [InputBinding] {
    switch (kind, role) {
    case (.tap(let body), .main), (.toggle(let body), .main), (.fire(let body), .main):
      body.bindings
    case (.turbo(let body), .main): body.bindings
    case (.swipe(let body), .main): body.bindings
    case (.macro(let body), .main): body.bindings
    case (.shake(let body), .main): body.bindings
    case (.tilt(let body), .left): body.left
    case (.tilt(let body), .right): body.right
    case (.tilt(let body), .forward): body.forward
    case (.tilt(let body), .back): body.back
    case (.tilt(let body), .mouseTilt): body.mouse
    case (.mouseLook(let body), .main): body.toggle
    case (.joystick(let body), .up): body.up
    case (.joystick(let body), .down): body.down
    case (.joystick(let body), .left): body.left
    case (.joystick(let body), .right): body.right
    case (.pinchRotate(let body), .zoomIn): body.zoomIn
    case (.pinchRotate(let body), .zoomOut): body.zoomOut
    case (.pinchRotate(let body), .rotateClockwise): body.rotateClockwise
    case (.pinchRotate(let body), .rotateCounterclockwise): body.rotateCounterclockwise
    default: []
    }
  }

  /// Does nothing for a role this control lacks.
  public mutating func setBindings(_ bindings: [InputBinding], for role: BindingRole) {
    func button(_ body: ButtonControl) -> ButtonControl {
      ButtonControl(at: body.at, bindings: bindings)
    }
    switch (kind, role) {
    case (.tap(let body), .main): kind = .tap(button(body))
    case (.toggle(let body), .main): kind = .toggle(button(body))
    case (.fire(let body), .main): kind = .fire(button(body))
    case (.turbo(var body), .main):
      body.bindings = bindings
      kind = .turbo(body)
    case (.swipe(var body), .main):
      body.bindings = bindings
      kind = .swipe(body)
    case (.shake(var body), .main):
      body.bindings = bindings
      kind = .shake(body)
    case (.tilt(var body), _):
      switch role {
      case .left: body.left = bindings
      case .right: body.right = bindings
      case .forward: body.forward = bindings
      case .back: body.back = bindings
      case .mouseTilt: body.mouse = bindings
      default: return
      }
      kind = .tilt(body)
    case (.macro(var body), .main):
      body.bindings = bindings
      kind = .macro(body)
    case (.mouseLook(var body), .main):
      body.toggle = bindings
      kind = .mouseLook(body)
    case (.joystick(var body), .up):
      body.up = bindings
      kind = .joystick(body)
    case (.joystick(var body), .down):
      body.down = bindings
      kind = .joystick(body)
    case (.joystick(var body), .left):
      body.left = bindings
      kind = .joystick(body)
    case (.joystick(var body), .right):
      body.right = bindings
      kind = .joystick(body)
    case (.pinchRotate(var body), .zoomIn):
      body.zoomIn = bindings
      kind = .pinchRotate(body)
    case (.pinchRotate(var body), .zoomOut):
      body.zoomOut = bindings
      kind = .pinchRotate(body)
    case (.pinchRotate(var body), .rotateClockwise):
      body.rotateClockwise = bindings
      kind = .pinchRotate(body)
    case (.pinchRotate(var body), .rotateCounterclockwise):
      body.rotateCounterclockwise = bindings
      kind = .pinchRotate(body)
    default: break
    }
  }

  // MARK: - Geometry
  //
  // `aspect` is the display's width divided by its height. Radii and distances
  // are fractions of the height.

  /// Where each handle acts on this picture.
  public func handles(aspect: Double) -> [(ControlHandle, ControlPoint)] {
    ControlFit(self, aspect: aspect).handles
  }

  func storedHandles(aspect: Double) -> [(ControlHandle, ControlPoint)] {
    switch kind {
    case .tap(let body), .toggle(let body), .fire(let body): return [(.body, body.at)]
    case .turbo(let body): return [(.body, body.at)]
    case .joystick(let body):
      let edge = ControlPoint(x: body.center.x + body.radius / aspect, y: body.center.y)
      return [(.body, body.center), (.radius, edge)]
    case .mouseLook(let body):
      let region = body.region
      return [
        (.body, ControlPoint(x: region.x + region.width / 2, y: region.y + region.height / 2)),
        (.corner, ControlPoint(x: region.x + region.width, y: region.y + region.height)),
      ]
    case .swipe(let body):
      return [(.body, body.from), (.end, body.end(aspect: aspect))]
    case .pinchRotate(let body):
      let edge = ControlPoint(x: body.center.x + body.radius / aspect, y: body.center.y)
      return [(.body, body.center), (.radius, edge)]
    case .tilt, .shake: return []
    case .macro(let body):
      return body.steps.enumerated().flatMap { index, step -> [(ControlHandle, ControlPoint)] in
        switch step {
        case .tap(let at, _): [(.step(index), at)]
        case .swipe(let from, let to, _): [(.step(index), from), (.stepEnd(index), to)]
        case .wait: []
        }
      }
    }
  }

  /// Drags one handle to `point`. Values stay inside what validation accepts.
  /// `body` is the middle of a mouse-look rectangle and moves a whole macro by
  /// its first position.
  public mutating func drag(_ handle: ControlHandle, to point: ControlPoint, aspect: Double) {
    guard point.x.isFinite, point.y.isFinite else { return }
    let spot = ControlPoint(x: Self.unit(point.x), y: Self.unit(point.y))
    guard type == .joystick || type == .pinchRotate || type == .swipe else {
      return dragHandle(handle, to: spot, aspect: aspect)
    }
    let fit = ControlFit(self, aspect: aspect)
    guard let start = fit.handles.first(where: { $0.0 == handle })?.1, start != spot else { return }
    var edited = fit.control
    edited.dragHandle(handle, to: spot, aspect: fit.aspect)
    let next = ControlFit(edited, aspect: fit.aspect)
    // A blocked move must not commit a temporary adjustment or add an undo step.
    // A diagonal swipe can miss the boundary by a rounding error.
    guard let end = next.handles.first(where: { $0.0 == handle })?.1,
      max(abs(end.x - start.x), abs(end.y - start.y)) > Double.ulpOfOne
    else { return }
    // Moving a control changes its position alone. A temporary size may
    // even be below the file format's minimum in a very narrow picture.
    switch (kind, next.control.kind) {
    case (.joystick(let old), .joystick(var body)):
      body.radius =
        handle == .body ? old.radius : max(body.radius, ControlLimits.joystickRadius.lowerBound)
      kind = .joystick(body)
    case (.pinchRotate(let old), .pinchRotate(var body)):
      body.radius =
        handle == .body ? old.radius : max(body.radius, ControlLimits.pinchRadius.lowerBound)
      kind = .pinchRotate(body)
    case (.swipe(let old), .swipe(var body)):
      body.distance =
        handle == .body ? old.distance : max(body.distance, ControlLimits.swipeDistance.lowerBound)
      kind = .swipe(body)
    default: break
    }
  }

  private mutating func dragHandle(_ handle: ControlHandle, to spot: ControlPoint, aspect: Double) {
    if handle == .body {
      guard let from = storedHandles(aspect: aspect).first?.1 else { return }
      return move(dx: spot.x - from.x, dy: spot.y - from.y)
    }
    func radius(from center: ControlPoint, in range: ClosedRange<Double>) -> Double {
      Self.clamp(hypot((spot.x - center.x) * aspect, spot.y - center.y), range)
    }
    switch kind {
    case .joystick(var body) where handle == .radius:
      body.radius = radius(from: body.center, in: ControlLimits.joystickRadius)
      kind = .joystick(body)
    case .pinchRotate(var body) where handle == .radius:
      body.radius = radius(from: body.center, in: ControlLimits.pinchRadius)
      kind = .pinchRotate(body)
    case .mouseLook(var body) where handle == .corner:
      let side = ControlLimits.regionSide.lowerBound
      body.region.x = min(body.region.x, 1 - side)
      body.region.y = min(body.region.y, 1 - side)
      body.region.width = max(spot.x - body.region.x, side)
      body.region.height = max(spot.y - body.region.y, side)
      kind = .mouseLook(body)
    case .swipe(var body) where handle == .end:
      let x = (spot.x - body.from.x) * aspect
      let y = spot.y - body.from.y
      let length = hypot(x, y)
      // At the start itself there is no direction to take.
      if length > 0 {
        var angle = atan2(y, x) * 180 / .pi
        if angle < 0 { angle += 360 }
        body.angle = angle
      }
      body.distance = Self.clamp(length, ControlLimits.swipeDistance)
      kind = .swipe(body)
    case .macro(var body):
      switch handle {
      case .step(let index) where body.steps.indices.contains(index):
        switch body.steps[index] {
        case .tap(_, let duration): body.steps[index] = .tap(at: spot, duration: duration)
        case .swipe(_, let to, let duration):
          body.steps[index] = .swipe(from: spot, to: to, duration: duration)
        case .wait: return
        }
      case .stepEnd(let index) where body.steps.indices.contains(index):
        guard case .swipe(let from, _, let duration) = body.steps[index] else { return }
        body.steps[index] = .swipe(from: from, to: spot, duration: duration)
      default: return
      }
      kind = .macro(body)
    default: break
    }
  }

  /// Moves the whole control, as far as all of it may go.
  public mutating func move(dx: Double, dy: Double) {
    guard dx.isFinite, dy.isFinite else { return }
    var points: [ControlPoint]
    switch kind {
    case .mouseLook(let body):
      let region = body.region
      points = [
        ControlPoint(x: region.x, y: region.y),
        ControlPoint(x: region.x + region.width, y: region.y + region.height),
      ]
    case .macro:
      points = storedHandles(aspect: 1).map(\.1)
    default:
      // The other handles of these may reach past the edge.
      points = storedHandles(aspect: 1).prefix(1).map(\.1)
    }
    guard !points.isEmpty else { return }
    let xs = points.map(\.x)
    let ys = points.map(\.y)
    let dx = min(max(dx, -xs.min()!), max(1 - xs.max()!, 0))
    let dy = min(max(dy, -ys.min()!), max(1 - ys.max()!, 0))
    func moved(_ point: ControlPoint) -> ControlPoint {
      ControlPoint(x: Self.unit(point.x + dx), y: Self.unit(point.y + dy))
    }
    switch kind {
    case .tap(let body):
      kind = .tap(ButtonControl(at: moved(body.at), bindings: body.bindings))
    case .toggle(let body):
      kind = .toggle(ButtonControl(at: moved(body.at), bindings: body.bindings))
    case .fire(let body):
      kind = .fire(ButtonControl(at: moved(body.at), bindings: body.bindings))
    case .turbo(var body):
      body.at = moved(body.at)
      kind = .turbo(body)
    case .joystick(var body):
      body.center = moved(body.center)
      kind = .joystick(body)
    case .mouseLook(var body):
      let origin = moved(ControlPoint(x: body.region.x, y: body.region.y))
      body.region.x = origin.x
      body.region.y = origin.y
      kind = .mouseLook(body)
    case .swipe(var body):
      body.from = moved(body.from)
      kind = .swipe(body)
    case .pinchRotate(var body):
      body.center = moved(body.center)
      kind = .pinchRotate(body)
    case .tilt, .shake: break
    case .macro(var body):
      body.steps = body.steps.map { step in
        switch step {
        case .tap(let at, let duration): .tap(at: moved(at), duration: duration)
        case .swipe(let from, let to, let duration):
          .swipe(from: moved(from), to: moved(to), duration: duration)
        case .wait: step
        }
      }
      kind = .macro(body)
    }
  }

  private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
    min(max(value, range.lowerBound), range.upperBound)
  }

  private static func unit(_ value: Double) -> Double {
    value.isFinite ? clamp(value, 0...1) : 0.5
  }
}

/// Something in a valid profile that will not work as it looks.
public enum ProfileWarning: Hashable, Sendable {
  /// At least one of these controls can never get the input.
  case shared(InputBinding, controls: [String])
  /// The key that switches the mapping off never reaches a control.
  case toggleKey(control: String)
  /// Escape releases the pointer while mouse-look holds it.
  case escape(control: String)
  /// Command keys belong to the Mac.
  case command(control: String)
  /// Nothing can capture the pointer.
  case noCaptureBinding(control: String)
  /// Mouse buttons on a fire control work only during mouse-look.
  case fireNeedsMouseLook(control: String)
  /// Clicks no longer reach Android.
  case takesLeftClick(control: String)

  /// The ids of the controls concerned.
  public var controls: [String] {
    switch self {
    case .shared(_, let controls): controls
    case .toggleKey(let control), .escape(let control), .command(let control),
      .noCaptureBinding(let control), .fireNeedsMouseLook(let control),
      .takesLeftClick(let control):
      [control]
    }
  }
}

extension ControlProfile {
  /// `prefix-1`, or the first number after it that no control has.
  public func unusedID(prefix: String) -> String {
    let taken = Set(controls.map(\.id))
    var number = 1
    while taken.contains("\(prefix)-\(number)") { number += 1 }
    return "\(prefix)-\(number)"
  }

  public var hasMouseLook: Bool {
    controls.contains { $0.type == .mouseLook }
  }

  public func warnings(toggleKey: UInt16) -> [ProfileWarning] {
    var warnings: [ProfileWarning] = []
    // In the order first seen, so that the list does not jump around.
    var order: [InputBinding] = []
    var users: [InputBinding: [(control: Control, role: BindingRole)]] = [:]
    for control in controls {
      for role in control.bindingRoles {
        for binding in control.bindings(for: role) {
          if users[binding] == nil { order.append(binding) }
          // The same binding twice in one list does no harm.
          if users[binding]?.contains(where: { $0.control.id == control.id && $0.role == role })
            != true
          {
            users[binding, default: []].append((control, role))
          }
        }
      }
    }

    for binding in order {
      let all = users[binding] ?? []
      let isMouse = if case .mouse = binding { true } else { false }
      // The first control takes an input, except that a fire control passes on
      // mouse buttons while the pointer is free.
      let captured = all.first
      let free = all.first { !(isMouse && $0.control.type == .fire) }
      let isDead = all.contains { user in
        let id = (user.control.id, user.role)
        let works = [captured, free].contains { other in
          other.map { ($0.control.id, $0.role) == id } ?? false
        }
        return !works
      }
      if isDead {
        var ids: [String] = []
        for user in all where !ids.contains(user.control.id) { ids.append(user.control.id) }
        warnings.append(.shared(binding, controls: ids))
      }
    }

    let captures = hasMouseLook
    for control in controls {
      let bindings = control.allBindings
      if bindings.contains(.key(toggleKey)) { warnings.append(.toggleKey(control: control.id)) }
      if captures && bindings.contains(.key(53)) { warnings.append(.escape(control: control.id)) }
      if bindings.contains(.key(54)) || bindings.contains(.key(55)) {
        warnings.append(.command(control: control.id))
      }
      switch control.kind {
      case .mouseLook(let body):
        if body.toggle.isEmpty { warnings.append(.noCaptureBinding(control: control.id)) }
      case .fire(let body):
        let usesMouse = body.bindings.contains { if case .mouse = $0 { true } else { false } }
        if usesMouse && !captures { warnings.append(.fireNeedsMouseLook(control: control.id)) }
      default: break
      }
      if control.type != .fire && bindings.contains(.mouse(.left)) {
        warnings.append(.takesLeftClick(control: control.id))
      }
    }
    return warnings
  }
}

/// A profile being edited, with what it was when last saved and the way back.
public struct ProfileHistory: Sendable {
  public private(set) var current: ControlProfile
  public private(set) var saved: ControlProfile
  private var undone: [ControlProfile] = []
  private var redone: [ControlProfile] = []
  private var mergeKey: String?

  public init(_ profile: ControlProfile) {
    current = profile
    saved = profile
  }

  public var canUndo: Bool { !undone.isEmpty }
  public var canRedo: Bool { !redone.isEmpty }
  public var hasUnsavedChanges: Bool { current != saved }

  /// Records a change. Changes in a row with the same `key`, such as the steps
  /// of one drag, undo together.
  public mutating func change(to profile: ControlProfile, merging key: String? = nil) {
    guard profile != current else { return }
    if key == nil || key != mergeKey { undone.append(current) }
    mergeKey = key
    current = profile
    redone = []
  }

  /// The next change starts a new step even with the same key.
  public mutating func endMerge() { mergeKey = nil }

  public mutating func undo() {
    guard let profile = undone.popLast() else { return }
    redone.append(current)
    current = profile
    mergeKey = nil
  }

  public mutating func redo() {
    guard let profile = redone.popLast() else { return }
    undone.append(current)
    current = profile
    mergeKey = nil
  }

  public mutating func markSaved() {
    markSaved(current)
  }

  /// A background save wrote this version. Any later edit is still unsaved.
  mutating func markSaved(_ profile: ControlProfile) {
    saved = profile
    mergeKey = nil
  }

  /// Goes back to the saved profile. This can be undone.
  public mutating func revert() {
    mergeKey = nil
    change(to: saved)
  }
}
