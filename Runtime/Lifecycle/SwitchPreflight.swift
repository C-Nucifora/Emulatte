/// The first half of a switch between instances. Every check and every question
/// comes in this order, and all of them before the other Android stops.
@MainActor
public enum SwitchPreflight {
  public enum Outcome: Equatable, Sendable {
    /// Everything is checked and `keep` has the plan.
    case ready
    /// The person cancelled a question.
    case cancelled
    /// The switch was over before the checks were.
    case superseded
  }

  /// - Parameters:
  ///   - isCurrent: Whether the switch still exists. It can end during any wait.
  ///   - choose: Nil if the person cancelled a question about the instance.
  ///   - needsEmptyDisk: The instance has no disks, so a start would make new ones.
  ///   - discard: Lets go of a plan that nobody needs any more.
  ///   - agreesToStop: Asks only if a stop would cut something off.
  public static func run<Chosen: Sendable, Plan: Sendable>(
    isCurrent: () -> Bool,
    choose: () async throws -> Chosen?,
    needsEmptyDisk: (Chosen) -> Bool,
    agreesToEmptyDisk: () async -> Bool,
    prepare: (Chosen) async throws -> Plan,
    discard: (Plan) -> Void,
    keep: (Plan, Chosen) -> Void,
    agreesToStop: () async -> Bool
  ) async throws -> Outcome {
    let chosen = try await choose()
    guard isCurrent() else { return .superseded }
    guard let chosen else { return .cancelled }
    if needsEmptyDisk(chosen) {
      guard await agreesToEmptyDisk() else { return .cancelled }
      guard isCurrent() else { return .superseded }
    }
    let plan = try await prepare(chosen)
    guard isCurrent() else {
      discard(plan)
      return .superseded
    }
    keep(plan, chosen)
    guard await agreesToStop() else { return .cancelled }
    return isCurrent() ? .ready : .superseded
  }
}
