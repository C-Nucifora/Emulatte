/// Tilts the phone in portrait. The optional mouse binding is held to steer.
public struct TiltControl: Codable, Equatable, Sendable {
  public var left: [InputBinding]
  public var right: [InputBinding]
  public var forward: [InputBinding]
  public var back: [InputBinding]
  public var mouse: [InputBinding]
  /// Degrees from upright, including on diagonals.
  public var maxAngle: Double
  /// Seconds to settle after a change of direction.
  public var responseTime: Double
  public var returnsToRest: Bool

  public init(
    left: [InputBinding] = [], right: [InputBinding] = [], forward: [InputBinding] = [],
    back: [InputBinding] = [], mouse: [InputBinding] = [], maxAngle: Double = 30,
    responseTime: Double = 0.18, returnsToRest: Bool = true
  ) {
    self.left = left
    self.right = right
    self.forward = forward
    self.back = back
    self.mouse = mouse
    self.maxAngle = maxAngle
    self.responseTime = responseTime
    self.returnsToRest = returnsToRest
  }
}

/// A burst of sideways acceleration.
public struct ShakeControl: Codable, Equatable, Sendable {
  public var bindings: [InputBinding]
  /// Peak linear acceleration in m/s².
  public var strength: Double
  /// Seconds.
  public var duration: Double

  public init(bindings: [InputBinding], strength: Double = 18, duration: Double = 0.5) {
    self.bindings = bindings
    self.strength = strength
    self.duration = duration
  }
}

extension ControlLimits {
  public static let tiltAngle = 1.0...90
  public static let tiltResponse = 0.1...2
  public static let shakeStrength = 0.1...29
  public static let shakeDuration = 0.1...5
}
