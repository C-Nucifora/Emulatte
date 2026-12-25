import Foundation

public struct PlayerError: LocalizedError, Sendable {
  public let message: String
  /// The folder of an Android instance that cannot be opened as it is.
  public let damagedInstance: URL?
  /// Removing that instance is a sensible way out. Never true for one whose
  /// data a restored backup would bring back.
  public let offersRemoval: Bool

  public init(_ message: String, damagedInstance: URL? = nil, offersRemoval: Bool = false) {
    self.message = message
    self.damagedInstance = damagedInstance
    self.offersRemoval = offersRemoval
  }

  public var errorDescription: String? { message }
}
