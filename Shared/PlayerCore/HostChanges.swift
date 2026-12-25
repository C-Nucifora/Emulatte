import Foundation

/// Watches notifications that macOS can post on any thread, such as a change of
/// the clock or the time zone, and reports them on the main actor.
public final class HostChanges: Sendable {
  public typealias Handler = @MainActor @Sendable (Notification.Name) -> Void

  // Tokens are opaque and only removed once, when nothing else uses them.
  private nonisolated(unsafe) let observers: [(center: NotificationCenter, token: any NSObjectProtocol)]

  public init(_ sources: [(NotificationCenter, Notification.Name)], changed: @escaping Handler) {
    observers = sources.map { center, name in
      let token = center.addObserver(forName: name, object: nil, queue: nil) { _ in
        Task { @MainActor in changed(name) }
      }
      return (center, token)
    }
  }

  deinit {
    for (center, token) in observers { center.removeObserver(token) }
  }
}
