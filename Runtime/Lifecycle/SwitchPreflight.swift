/// Checks before a launcher starts an instance or switches to another one.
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

  /// Only a manual start or a waiting launcher can ask for an empty disk.
  /// Otherwise finish on this turn. A launcher can also leave before the
  /// question reaches the run loop. Only recheck when nobody saw it.
  package static func confirmSetup(
    requested: @escaping @MainActor () -> Bool,
    enqueue: (@escaping @MainActor () -> Bool?) async -> Bool?,
    confirm: @escaping @MainActor () -> Bool
  ) async -> Bool {
    while requested() {
      let answer = await enqueue { requested() ? confirm() : nil }
      if let answer { return answer }
    }
    return false
  }

  /// All checks and questions come before stopping the other Android.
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
