import Synchronization

/// How this process reaches the engine of each session that it has a way to.
/// Nothing in a session's record opens a connection that was passed.
public enum SessionRoutes {
  private static let routes = Mutex<[String: EngineRoute]>([:])

  public static func route(for session: String) -> EngineRoute? {
    routes.withLock { $0[session] }
  }

  /// Keeps the route for as long as somebody holds this. A start that fails
  /// halfway drops it, and with it the engine's channel.
  public final class Registration: Sendable {
    private let session: String
    private let route: EngineRoute

    public init(_ route: EngineRoute, for session: String) {
      self.session = session
      self.route = route
      SessionRoutes.routes.withLock { $0[session] = route }
    }

    deinit {
      // A later link of the same session has its own.
      SessionRoutes.routes.withLock { if $0[session] == route { $0[session] = nil } }
    }
  }
}
