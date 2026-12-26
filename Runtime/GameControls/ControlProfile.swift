import Foundation

/// A place in the Android picture. Both coordinates run from 0 to 1, with the
/// origin at the top left.
public struct ControlPoint: Codable, Equatable, Sendable {
  public var x: Double
  public var y: Double

  public init(x: Double, y: Double) {
    self.x = x
    self.y = y
  }
}

/// A rectangle in the same coordinates as `ControlPoint`.
public struct ControlRegion: Codable, Equatable, Sendable {
  public var x: Double
  public var y: Double
  public var width: Double
  public var height: Double

  public init(x: Double, y: Double, width: Double, height: Double) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
}

/// A finger on one spot. `tap`, `toggle` and `fire` use it.
public struct ButtonControl: Codable, Equatable, Sendable {
  public var at: ControlPoint
  public var bindings: [InputBinding]

  public init(at: ControlPoint, bindings: [InputBinding]) {
    self.at = at
    self.bindings = bindings
  }
}

public struct TurboControl: Codable, Equatable, Sendable {
  public var at: ControlPoint
  public var bindings: [InputBinding]
  public var tapsPerSecond: Double

  public init(at: ControlPoint, bindings: [InputBinding], tapsPerSecond: Double = 10) {
    self.at = at
    self.bindings = bindings
    self.tapsPerSecond = tapsPerSecond
  }
}

public struct JoystickControl: Codable, Equatable, Sendable {
  public var center: ControlPoint
  /// A fraction of the display height, so the stick stays round.
  public var radius: Double
  public var up: [InputBinding]
  public var down: [InputBinding]
  public var left: [InputBinding]
  public var right: [InputBinding]
  /// A controller stick that drives the same finger. Held keys win over it.
  public var stick: ControllerSide?
  /// The part of the stick's travel that counts as rest.
  public var deadZone: Double
  /// Seconds the finger takes from the center to the edge.
  public var travelTime: Double

  public init(
    center: ControlPoint, radius: Double, up: [InputBinding], down: [InputBinding],
    left: [InputBinding], right: [InputBinding], stick: ControllerSide? = nil,
    deadZone: Double = 0.15, travelTime: Double = 0.08
  ) {
    self.center = center
    self.radius = radius
    self.up = up
    self.down = down
    self.left = left
    self.right = right
    self.stick = stick
    self.deadZone = deadZone
    self.travelTime = travelTime
  }
}

public struct MouseLookControl: Codable, Equatable, Sendable {
  /// The finger starts in the middle and never leaves this rectangle.
  public var region: ControlRegion
  /// At 1, a thousand points of mouse travel move the finger by the display's
  /// height.
  public var sensitivity: Double
  public var invertY: Bool
  /// Bindings that turn capture on and off.
  public var toggle: [InputBinding]
  /// A controller stick that looks around, with or without mouse capture.
  public var stick: ControllerSide?
  /// Display heights per second at full stick.
  public var stickSpeed: Double
  public var deadZone: Double

  public init(
    region: ControlRegion, sensitivity: Double = 1, invertY: Bool = false,
    toggle: [InputBinding], stick: ControllerSide? = nil, stickSpeed: Double = 1,
    deadZone: Double = 0.15
  ) {
    self.region = region
    self.sensitivity = sensitivity
    self.invertY = invertY
    self.toggle = toggle
    self.stick = stick
    self.stickSpeed = stickSpeed
    self.deadZone = deadZone
  }
}

public struct SwipeControl: Codable, Equatable, Sendable {
  public var from: ControlPoint
  /// Degrees clockwise from rightward: 0 is right, 90 down, 180 left, 270 up.
  public var angle: Double
  /// A fraction of the display height.
  public var distance: Double
  public var duration: Double
  public var bindings: [InputBinding]

  public init(
    from: ControlPoint, angle: Double, distance: Double, duration: Double = 0.15,
    bindings: [InputBinding]
  ) {
    self.from = from
    self.angle = angle
    self.distance = distance
    self.duration = duration
    self.bindings = bindings
  }
}

/// Two fingers on opposite sides of a point.
public struct PinchRotateControl: Codable, Equatable, Sendable {
  public var center: ControlPoint
  /// The farthest either finger gets from the center, as a fraction of the
  /// display height.
  public var radius: Double
  /// Whether trackpad magnify and rotate gestures drive these fingers.
  public var trackpad: Bool
  public var zoomIn: [InputBinding]
  public var zoomOut: [InputBinding]
  public var rotateClockwise: [InputBinding]
  public var rotateCounterclockwise: [InputBinding]
  /// Doublings, or halvings, per second while a zoom binding is held.
  public var zoomSpeed: Double
  /// Degrees per second while a rotate binding is held.
  public var rotationSpeed: Double

  public init(
    center: ControlPoint, radius: Double, trackpad: Bool = true,
    zoomIn: [InputBinding] = [], zoomOut: [InputBinding] = [],
    rotateClockwise: [InputBinding] = [], rotateCounterclockwise: [InputBinding] = [],
    zoomSpeed: Double = 1, rotationSpeed: Double = 90
  ) {
    self.center = center
    self.radius = radius
    self.trackpad = trackpad
    self.zoomIn = zoomIn
    self.zoomOut = zoomOut
    self.rotateClockwise = rotateClockwise
    self.rotateCounterclockwise = rotateCounterclockwise
    self.zoomSpeed = zoomSpeed
    self.rotationSpeed = rotationSpeed
  }
}

public enum MacroStep: Equatable, Sendable {
  case tap(at: ControlPoint, duration: Double)
  case swipe(from: ControlPoint, to: ControlPoint, duration: Double)
  case wait(duration: Double)
}

/// Written as `{"type": "tap", "at": ..., "duration": ...}`.
extension MacroStep: Codable {
  private enum CodingKeys: String, CodingKey { case type, at, from, to, duration }
  private enum StepType: String, Codable { case tap, swipe, wait }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let duration = try values.decode(Double.self, forKey: .duration)
    switch try values.decode(StepType.self, forKey: .type) {
    case .tap:
      self = .tap(at: try values.decode(ControlPoint.self, forKey: .at), duration: duration)
    case .swipe:
      self = .swipe(
        from: try values.decode(ControlPoint.self, forKey: .from),
        to: try values.decode(ControlPoint.self, forKey: .to), duration: duration)
    case .wait:
      self = .wait(duration: duration)
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .tap(let at, let duration):
      try values.encode(StepType.tap, forKey: .type)
      try values.encode(at, forKey: .at)
      try values.encode(duration, forKey: .duration)
    case .swipe(let from, let to, let duration):
      try values.encode(StepType.swipe, forKey: .type)
      try values.encode(from, forKey: .from)
      try values.encode(to, forKey: .to)
      try values.encode(duration, forKey: .duration)
    case .wait(let duration):
      try values.encode(StepType.wait, forKey: .type)
      try values.encode(duration, forKey: .duration)
    }
  }
}

public enum MacroSpeed: Double, Codable, CaseIterable, Sendable {
  case half = 0.5
  case normal = 1
  case double = 2
  case quadruple = 4
}

/// Timed taps, swipes and waits. The count includes the first run.
public struct MacroControl: Codable, Equatable, Sendable {
  public var bindings: [InputBinding]
  public var steps: [MacroStep]
  public var repeatCount: Int
  public var speed: MacroSpeed

  public init(
    bindings: [InputBinding], steps: [MacroStep], repeatCount: Int = 1, speed: MacroSpeed = .normal
  ) {
    self.bindings = bindings
    self.steps = steps
    self.repeatCount = repeatCount
    self.speed = speed
  }

  private enum CodingKeys: CodingKey { case bindings, steps, repeatCount, speed }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    bindings = try values.decode([InputBinding].self, forKey: .bindings)
    steps = try values.decode([MacroStep].self, forKey: .steps)
    repeatCount = values.contains(.repeatCount) ? try values.decode(Int.self, forKey: .repeatCount) : 1
    speed = values.contains(.speed) ? try values.decode(MacroSpeed.self, forKey: .speed) : .normal
  }

  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(bindings, forKey: .bindings)
    try values.encode(steps, forKey: .steps)
    if repeatCount != 1 { try values.encode(repeatCount, forKey: .repeatCount) }
    if speed != .normal { try values.encode(speed, forKey: .speed) }
  }
}

public enum ControlKind: Equatable, Sendable {
  /// Down while a binding is held.
  case tap(ButtonControl)
  /// One press puts the finger down and the next lifts it.
  case toggle(ButtonControl)
  /// Taps repeatedly while a binding is held.
  case turbo(TurboControl)
  case joystick(JoystickControl)
  case mouseLook(MouseLookControl)
  /// A tap button whose mouse bindings work only during mouse-look capture, so
  /// the pointer stays usable in menus.
  case fire(ButtonControl)
  case swipe(SwipeControl)
  case pinchRotate(PinchRotateControl)
  case macro(MacroControl)
  case tilt(TiltControl)
  case shake(ShakeControl)
}

public struct Control: Equatable, Sendable, Identifiable {
  /// Unique within its profile.
  public var id: String
  public var label: String
  public var kind: ControlKind

  public init(id: String, label: String, kind: ControlKind) {
    self.id = id
    self.label = label
    self.kind = kind
  }
}

/// Written as one object: `id`, `label`, `type` and the members of that type.
extension Control: Codable {
  private enum CodingKeys: String, CodingKey { case id, label, type }
  private enum KindName: String, Codable {
    case tap, toggle, turbo, joystick, mouseLook, fire, swipe, pinchRotate, macro, tilt, shake
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(String.self, forKey: .id)
    label = try values.decode(String.self, forKey: .label)
    switch try values.decode(KindName.self, forKey: .type) {
    case .tap: kind = .tap(try ButtonControl(from: decoder))
    case .toggle: kind = .toggle(try ButtonControl(from: decoder))
    case .turbo: kind = .turbo(try TurboControl(from: decoder))
    case .joystick: kind = .joystick(try JoystickControl(from: decoder))
    case .mouseLook: kind = .mouseLook(try MouseLookControl(from: decoder))
    case .fire: kind = .fire(try ButtonControl(from: decoder))
    case .swipe: kind = .swipe(try SwipeControl(from: decoder))
    case .pinchRotate: kind = .pinchRotate(try PinchRotateControl(from: decoder))
    case .tilt: kind = .tilt(try TiltControl(from: decoder))
    case .shake: kind = .shake(try ShakeControl(from: decoder))
    case .macro: kind = .macro(try MacroControl(from: decoder))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(id, forKey: .id)
    try values.encode(label, forKey: .label)
    func write(_ name: KindName, _ body: some Encodable) throws {
      try values.encode(name, forKey: .type)
      try body.encode(to: encoder)
    }
    switch kind {
    case .tap(let body): try write(.tap, body)
    case .toggle(let body): try write(.toggle, body)
    case .turbo(let body): try write(.turbo, body)
    case .joystick(let body): try write(.joystick, body)
    case .mouseLook(let body): try write(.mouseLook, body)
    case .fire(let body): try write(.fire, body)
    case .swipe(let body): try write(.swipe, body)
    case .pinchRotate(let body): try write(.pinchRotate, body)
    case .tilt(let body): try write(.tilt, body)
    case .shake(let body): try write(.shake, body)
    case .macro(let body): try write(.macro, body)
    }
  }
}

/// The controls for one game.
///
/// Each input drives the first control in the list that binds it.
public struct ControlProfile: Codable, Equatable, Sendable {
  public static let currentVersion = 3

  public var version: Int
  public var name: String
  public var controls: [Control]

  public init(name: String, controls: [Control] = []) {
    version = Self.currentVersion
    self.name = name
    self.controls = controls
  }

  /// Whether any control listens to a controller.
  public var usesController: Bool {
    controls.contains { control in
      switch control.kind {
      case .joystick(let body) where body.stick != nil: true
      case .mouseLook(let body) where body.stick != nil: true
      default:
        control.allBindings.contains { binding in
          switch binding {
          case .controller, .trigger: true
          case .key, .mouse, .scroll: false
          }
        }
      }
    }
  }
}

extension Control {
  var allBindings: [InputBinding] {
    switch kind {
    case .tap(let body), .toggle(let body), .fire(let body): body.bindings
    case .turbo(let body): body.bindings
    case .joystick(let body): body.up + body.down + body.left + body.right
    case .mouseLook(let body): body.toggle
    case .swipe(let body): body.bindings
    case .pinchRotate(let body):
      body.zoomIn + body.zoomOut + body.rotateClockwise + body.rotateCounterclockwise
    case .macro(let body): body.bindings
    case .shake(let body): body.bindings
    case .tilt(let body): body.left + body.right + body.forward + body.back + body.mouse
    }
  }
}
