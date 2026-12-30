import Foundation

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

/// The link that a launcher has, from the first request for one until it quits.
@MainActor
public final class LauncherLinkHolder<Link: AnyObject> {
  public private(set) var link: Link?
  /// Which link that is. The news of an older one's end can come late.
  private var id: UUID?
  /// A link that ends now gets a successor.
  private var opensAgain = false
  private let closeLink: (Link) -> Void

  public init(close: @escaping (Link) -> Void) { closeLink = close }

  /// `PanelStart.run` with this launcher's link. `open` gets the name to ask `endsLauncher`
  /// about. `canRetry` runs after the first link is closed, and can throw.
  public func start<Panel>(
    open: (_ id: UUID) async throws -> Link,
    panel: (Link) async throws -> Panel,
    canRetry: () throws -> Void
  ) async throws -> Panel {
    try Task.checkCancellation()
    close()
    var attempt = UUID()
    id = attempt
    // The launcher can close and reopen while either request is in flight.
    func checkAttempt() throws {
      guard id == attempt else { throw CancellationError() }
      try Task.checkCancellation()
    }
    do {
      let result = try await PanelStart.run(
        open: { isLast in
          try checkAttempt()
          opensAgain = !isLast
          let opened = try await open(attempt)
          guard id == attempt, !Task.isCancelled else {
            closeLink(opened)
            throw CancellationError()
          }
          link = opened
          return opened
        }, panel: panel,
        reset: {
          try checkAttempt()
          close()
          attempt = UUID()
          id = attempt
          try canRetry()
        })
      try checkAttempt()
      opensAgain = false
      return result
    } catch {
      guard id == attempt else { throw CancellationError() }
      close()
      try Task.checkCancellation()
      throw error
    }
  }

  /// Whether the launcher has to quit because the manager has closed this link. Not for one
  /// that it closed itself, or that gets a successor.
  public func endsLauncher(_ id: UUID) -> Bool { self.id == id && !opensAgain }

  public func close() {
    let old = link
    link = nil
    id = nil
    if let old { closeLink(old) }
  }
}
