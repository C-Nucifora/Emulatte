import Foundation

public struct VirtualWindowID: Equatable, Hashable, Sendable {
  public let session: UUID
  public let window: Int64
  public let generation: Int64

  public init(session: UUID, window: Int64, generation: Int64) {
    self.session = session
    self.window = window
    self.generation = generation
  }
}
