import Foundation

public enum MouseButton: String, Codable, Hashable, Sendable, CaseIterable {
  case left, right, middle, back, forward
}

public enum ControllerButton: String, Codable, Hashable, Sendable, CaseIterable {
  case a, b, x, y
  case leftShoulder, rightShoulder, leftStick, rightStick
  case start, select, mode
  case dpadUp, dpadDown, dpadLeft, dpadRight
}

/// A controller trigger or stick.
public enum ControllerSide: String, Codable, Hashable, Sendable, CaseIterable {
  case left, right
}

/// Wheel directions with AppKit's signs: a positive vertical delta is up and a
/// positive horizontal delta is left.
public enum ScrollDirection: String, Codable, Hashable, Sendable, CaseIterable {
  case up, down, left, right
}

/// Something on the Mac that can drive a control.
public enum InputBinding: Hashable, Sendable {
  /// A Mac virtual key code.
  case key(UInt16)
  case mouse(MouseButton)
  case controller(ControllerButton)
  case trigger(ControllerSide)
  /// Momentary. A wheel step cannot be held.
  case scroll(ScrollDirection)
}

/// Written as an object with one member, such as `{"key": 13}`.
extension InputBinding: Codable {
  private enum CodingKeys: String, CodingKey {
    case key, mouse, controller, trigger, scroll, invalid

    // Keep unknown fields in allKeys so a second assignment cannot disappear on import.
    init(stringValue: String) {
      self = Self(rawValue: stringValue) ?? .invalid
    }
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let keys = values.allKeys
    let kind = keys.count == 1 ? keys[0] : .invalid
    switch kind {
    case .key: self = .key(try values.decode(UInt16.self, forKey: kind))
    case .mouse: self = .mouse(try values.decode(MouseButton.self, forKey: kind))
    case .controller: self = .controller(try values.decode(ControllerButton.self, forKey: kind))
    case .trigger: self = .trigger(try values.decode(ControllerSide.self, forKey: kind))
    case .scroll: self = .scroll(try values.decode(ScrollDirection.self, forKey: kind))
    case .invalid:
      throw DecodingError.dataCorrupted(
        .init(
          codingPath: decoder.codingPath,
          debugDescription: "a binding needs exactly one of key, mouse, controller, trigger, scroll"
        ))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .key(let code): try values.encode(code, forKey: .key)
    case .mouse(let button): try values.encode(button, forKey: .mouse)
    case .controller(let button): try values.encode(button, forKey: .controller)
    case .trigger(let side): try values.encode(side, forKey: .trigger)
    case .scroll(let direction): try values.encode(direction, forKey: .scroll)
    }
  }
}

/// The whole state of one controller. A default value releases everything.
public struct ControllerState: Equatable, Sendable {
  public var buttons: Set<ControllerButton>
  /// Stick axes run from -1 to 1. Right and down are positive.
  public var leftX: Double
  public var leftY: Double
  public var rightX: Double
  public var rightY: Double
  /// Triggers run from 0 to 1.
  public var leftTrigger: Double
  public var rightTrigger: Double

  public init(
    buttons: Set<ControllerButton> = [], leftX: Double = 0, leftY: Double = 0,
    rightX: Double = 0, rightY: Double = 0, leftTrigger: Double = 0, rightTrigger: Double = 0
  ) {
    self.buttons = buttons
    self.leftX = leftX
    self.leftY = leftY
    self.rightX = rightX
    self.rightY = rightY
    self.leftTrigger = leftTrigger
    self.rightTrigger = rightTrigger
  }
}

/// Where a trackpad gesture is in its life.
public enum GesturePhase: Equatable, Sendable {
  case began, changed, ended
}

/// One thing that happened on the Mac.
public enum GameInput: Equatable, Sendable {
  case keyDown(UInt16)
  case keyUp(UInt16)
  /// Keys released together when Command takes over.
  case keysUp([UInt16])
  case mouseDown(MouseButton)
  case mouseUp(MouseButton)
  /// Raw pointer movement in points. Right and down are positive.
  case pointerDelta(dx: Double, dy: Double)
  /// Wheel steps with AppKit's signs. One whole step triggers a binding.
  case scroll(dx: Double, dy: Double)
  /// `NSEvent.magnification`: the change in scale, where 0.1 is 10% larger.
  case magnify(Double, phase: GesturePhase)
  /// `NSEvent.rotation`: degrees, counterclockwise positive.
  case rotate(degrees: Double, phase: GesturePhase)
  case controller(ControllerState)
  /// Turns mouse-look capture on or off without a binding.
  case setMouseCapture(Bool)
  /// Contacts the host holds itself, such as its pointer finger.
  case reserveContacts(Int)
  /// Releases everything and ends mouse-look capture.
  case focusLost
  /// One shake from the Game menu, without a profile binding.
  case shake
  /// Nothing happened, but time passed.
  case tick
}

public enum ContactPhase: Equatable, Sendable {
  case down, move, up
}

/// One change to one finger. Positions are display pixels from the top left.
public struct ContactUpdate: Equatable, Sendable {
  public var id: Int
  public var phase: ContactPhase
  public var x: Double
  public var y: Double

  /// Retain the original tap for ControlsSession. Multiplying by a new
  /// display size and dividing back can shift a tap across a half step.
  var tap: ControlPoint?

  var pixels: Vector { Vector(x: x, y: y) }

  // Public updates compare by contact, phase and pixel position as before.
  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.phase == rhs.phase && lhs.x == rhs.x && lhs.y == rhs.y
  }

  public init(id: Int, phase: ContactPhase, x: Double, y: Double) {
    self.id = id
    self.phase = phase
    self.x = x
    self.y = y
  }
}
