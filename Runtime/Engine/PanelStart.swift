/// How a launcher gets its link and, with that, its panel.
public enum PanelStart {
  /// Opens a link and takes a panel through it. If the manager drops the request, or the
  /// link ends before there is a panel, this does both once more, and never again.
  ///
  /// A refusal with a reason is an answer and ends it at once, as does a manager that says
  /// nothing until the time is up. `open` hears whether it is the last try. `reset` clears
  /// away what the first one left, and can throw if another makes no sense.
  public static func run<Link, Panel>(
    isolation: isolated (any Actor)? = #isolation,
    open: (_ isLast: Bool) async throws -> Link,
    panel: (Link) async throws -> Panel,
    reset: () throws -> Void
  ) async throws -> Panel {
    do {
      return try await panel(try await open(false))
    } catch EngineError.disconnected {
      try Task.checkCancellation()
      try reset()
    }
    return try await panel(try await open(true))
  }
}
