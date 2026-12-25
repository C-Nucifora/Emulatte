import Foundation
import Synchronization

/// Tracks a recording from the menu action through asynchronous file creation
/// and the first picture. A cancelled request can never start a later movie.
@MainActor
package final class WindowRecording {
  package final class Request: Sendable {
    private enum Phase { case opening, waiting, writing, stopped }
    private let phase = Mutex(Phase.opening)

    fileprivate init() {}
    package var isOpening: Bool { phase.withLock { $0 == .opening } }
    fileprivate func start() { phase.withLock { $0 = .waiting } }
    fileprivate func stop() { phase.withLock { $0 = .stopped } }

    /// The live tap may receive the refresh that answers the initial still.
    /// Once any frame has arrived, ignore that still and keep the live frames.
    package func takeFrame(initial: Bool) -> Bool {
      phase.withLock { phase in
        switch phase {
        case .opening, .stopped: return false
        case .waiting:
          phase = .writing
          return true
        case .writing: return !initial
        }
      }
    }
  }

  package private(set) var request: Request?
  package private(set) var since: TimeInterval?
  private var pausedAt: TimeInterval?

  package init() {}

  package func begin() -> Request? {
    guard pausedAt == nil, request == nil else { return nil }
    let next = Request()
    request = next
    return next
  }

  package func start(_ opened: Request, at time: TimeInterval) -> Bool {
    guard request === opened, opened.isOpening else { return false }
    opened.start()
    since = time
    return true
  }

  package func setPaused(_ paused: Bool, at time: TimeInterval) {
    if paused {
      guard pausedAt == nil else { return }
      pausedAt = time
      if since == nil { stop() }
    } else if let pausedAt {
      if let since { self.since = since + time - pausedAt }
      self.pausedAt = nil
    }
  }

  package func stop() {
    request?.stop()
    request = nil
    since = nil
  }
}
