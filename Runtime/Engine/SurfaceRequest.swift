import Foundation

/// Decides when one window may ask the engine for surface frames, and which
/// offers are answers to that.
///
/// Two things must be known first. The session must be published, because the
/// engine hands surfaces only to the holder of that session's lock on the
/// window's display. And the engine must list `surfaces` among its features,
/// because an older engine does not know the command. Without the word the
/// window never asks, takes no offer, and keeps getting its frames through the
/// shared memory ring.
public struct SurfaceRequest: Equatable, Sendable {
  /// The word in the engine's answer to `features`.
  public static let feature = "surfaces"

  /// The display index, 0 to 15. Display 0 is Android System.
  public let window: Int
  private var session: UUID?
  private var features: Set<String>?
  private var isSent = false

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

  /// The command is due once, when both are known and the engine has the feature.
  private mutating func next() -> SurfaceCommand? {
    guard !isSent, let session, let features, features.contains(Self.feature),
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
