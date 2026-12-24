/// A Mac virtual key and a point in the visible Android frame.
/// Both coordinates run from 0 to 1, with the origin at the top left.
public struct TouchBinding: Codable, Equatable, Sendable {
  public var keyCode: UInt16
  public var label: String
  public var x: Double
  public var y: Double

  public init(keyCode: UInt16, label: String, x: Double, y: Double) {
    self.keyCode = keyCode
    self.label = label
    self.x = x
    self.y = y
  }
}
