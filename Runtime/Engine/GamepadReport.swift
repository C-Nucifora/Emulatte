/// The guest's Xbox controller. A default report releases every control.
public struct GamepadReport: Equatable, Sendable {
  /// Bits 6 through 11 are unused. The triggers and D-pad travel as axes.
  public struct Buttons: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let a = Self(rawValue: 1 << 0)
    public static let b = Self(rawValue: 1 << 1)
    public static let x = Self(rawValue: 1 << 2)
    public static let y = Self(rawValue: 1 << 3)
    public static let leftShoulder = Self(rawValue: 1 << 4)
    public static let rightShoulder = Self(rawValue: 1 << 5)
    public static let leftStick = Self(rawValue: 1 << 12)
    public static let rightStick = Self(rawValue: 1 << 13)
    public static let start = Self(rawValue: 1 << 14)
    public static let select = Self(rawValue: 1 << 15)
    public static let mode = Self(rawValue: 1 << 16)
  }

  public var buttons: Buttons = []
  /// Stick axes run from -1 to 1. Right and down are positive.
  public var leftX: Float = 0
  public var leftY: Float = 0
  public var rightX: Float = 0
  public var rightY: Float = 0
  /// Triggers run from 0 at rest to 1 at full travel.
  public var leftTrigger: Float = 0
  public var rightTrigger: Float = 0
  /// The D-pad uses -1, 0 or 1 per axis. Right and down are positive.
  public var hatX = 0
  public var hatY = 0

  public init() {}

  var encoded: String {
    let x = min(max(hatX, -1), 1)
    let y = min(max(hatY, -1), 1)
    return "gamepad \(buttons.rawValue) \(stick(leftX)) \(stick(leftY))"
      + " \(stick(rightX)) \(stick(rightY))"
      + " \(Self.encodedTrigger(leftTrigger)) \(Self.encodedTrigger(rightTrigger)) \(x) \(y)"
  }

  package var encodedLeftStick: (Int, Int) { (stick(leftX), stick(leftY)) }
  package var encodedRightStick: (Int, Int) { (stick(rightX), stick(rightY)) }

  private func stick(_ value: Float) -> Int {
    guard value.isFinite else { return 0 }
    let scale: Float = value < 0 ? 32768 : 32767
    return Int((min(max(value, -1), 1) * scale).rounded())
  }

  package static func encodedTrigger(_ value: Float) -> Int {
    value > 0 ? Int((min(value, 1) * 1023).rounded()) : 0
  }
}
