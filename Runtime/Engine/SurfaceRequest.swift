import Foundation

/// Decides when one window may ask the engine for surface frames, and which
/// offers are answers to that.
///
/// Two things must be known first. The session must be published, because the
/// engine hands surfaces only to the holder of that session's lock on the
/// window's display. And the engine must list both words of `features` below.
/// Without either word the window never asks, takes no offer, and keeps getting
/// its frames through the shared memory ring.
public struct SurfaceRequest: Equatable, Sendable {
  /// The words the engine's answer to `features` must hold. `surfaces` says that
  /// it knows the `surface-` commands. `surface-subscriptions` says that it
  /// follows the rules for a display with a pool and no subscriber.
  public static let features: Set<String> = ["surfaces", "surface-subscriptions"]

  /// The display index, 0 to 15. Display 0 is Android System.
  public let window: Int
  private var session: UUID?
  private var features: Set<String>?
  private var isSent = false
  private var retryOnShow = false

  public init(window: Int) {
    self.window = window
  }

  /// The session record exists. Returns `surface-enable` if it is now due.
  public mutating func found(session: UUID) -> SurfaceCommand? {
    if self.session == nil { self.session = session }
    return next()
  }

  /// The engine answered `features`. Returns `surface-enable` if it is now due.
  public mutating func found(features: Set<String>) -> SurfaceCommand? {
    if self.features == nil { self.features = features }
    return next()
  }

  /// A fallback leaves the engine on the ring until it hears another enable.
  /// Asking again during an import would withdraw the offer being fetched.
  public mutating func visibilityChanged(visible: Bool, hasSurfaces: Bool) -> SurfaceCommand? {
    guard visible else {
      retryOnShow = isSent
      return nil
    }
    defer { retryOnShow = false }
    guard retryOnShow, !hasSurfaces, let session else { return nil }
    return .enable(window: UInt64(window), session: session)
  }

  /// Ask once when both are known and the engine has both words.
  private mutating func next() -> SurfaceCommand? {
    // The gate. An engine that lists `surfaces` alone loses slots: a frame that
    // finishes just after a window hides keeps its slot for good, a frame lent on
    // a connection that drops is never seen, a hidden window that changes size
    // stays on the ring, and a replayed layout retires a pool silently. Windows
    // on such an engine freeze after a few hides, so it is never asked.
    guard !isSent, let session, let features, features.isSuperset(of: Self.features),
      EngineCommand.displays.contains(window)
    else { return nil }
    isSent = true
    return .enable(window: UInt64(window), session: session)
  }

  /// The session to fetch a pool's surfaces with. Nil for a pool of another
  /// window, and for one this window did not ask for.
  public func session(for pool: SurfaceGeneration) -> UUID? {
    isSent && pool.window == UInt64(exactly: window) ? session : nil
  }
}
