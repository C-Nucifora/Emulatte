/// The version and build variant printed by avo-vmm.
public struct EngineIdentity: Equatable, Sendable {
  public let version: String
  public let variant: String
  public var line: String { "avo-vmm \(version) \(variant)" }

  public init?(line: String) {
    guard let match = line.wholeMatch(
      of: /(?:\[vmm\] )?avo-vmm ([0-9][0-9a-zA-Z.+-]*) (release|developer)\n?/)
    else { return nil }
    version = String(match.1)
    variant = String(match.2)
  }
}
