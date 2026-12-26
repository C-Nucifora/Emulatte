import Foundation
import EngineClient

/// Each process has one Android session. Keep pause and resume on a stable
/// socket while the set of visible displays changes.
@MainActor
final class WindowEvents {
  static let shared = WindowEvents()

  private var windows: [ObjectIdentifier: DisplayWindow] = [:]
  private var subscriptions = WindowSubscriptions<ObjectIdentifier>()
  private var events: Task<Void, Never>?
  private var frames: Task<Void, Never>?
  private var filtered = false
  private var health: [Stream: StreamHealth] = [:]
  private var failing: Set<Stream> = []

  private enum Stream { case events, frames }
  /// The engine's features, once the stream that carries surface offers is open.
  private var features: Set<String>?

  func show(_ window: DisplayWindow) {
    let id = ObjectIdentifier(window)
    guard windows[id] == nil else { return }
    windows[id] = window
    window.setStreamFailing(!failing.isEmpty)
    if let features { window.engineAnswered(features) }
    if events == nil {
      let route = window.route
      events = Task { [control = window.control] in
        do {
          let features = try await readFeatures(control)
          try Task.checkCancellation()
          let subscription = FrameSubscription.requesting([], features: features)
          filtered = subscription != .all
          updateFrames(route: route)
          try await listen(
            route: route, subscription: subscription, as: .events, features: features)
        } catch { report(error) }
      }
    }
  }

  /// Displays that the process still subscribes to, or nil on an unfiltered
  /// stream. A covered view alone does not establish surface rule 20.
  func update(_ window: DisplayWindow) -> Set<Int>? {
    let id = ObjectIdentifier(window)
    guard windows[id] != nil else { return nil }
    if subscriptions.update(id, showing: window.visibleDisplay) {
      updateFrames(route: window.route)
    }
    return filtered ? subscriptions.displays : nil
  }

  func close(_ window: DisplayWindow) {
    let id = ObjectIdentifier(window)
    windows[id] = nil
    if subscriptions.update(id, showing: nil) { updateFrames(route: window.route) }
    if windows.isEmpty {
      events?.cancel()
      events = nil
      filtered = false
      health = [:]
      failing = []
      features = nil
    }
  }

  private func updateFrames(route: EngineRoute) {
    guard filtered else { return }
    frames?.cancel()
    frames = nil
    let displays = subscriptions.displays
    guard !displays.isEmpty else {
      // Nothing is asked for, so nothing is failing.
      health[.frames] = nil
      setFailing(.frames, false)
      return
    }
    frames = Task {
      do {
        try await listen(route: route, subscription: .displays(displays), as: .frames)
      } catch { report(error) }
    }
  }

  private func setFailing(_ stream: Stream, _ value: Bool) {
    if value { failing.insert(stream) } else { failing.remove(stream) }
    for window in windows.values { window.setStreamFailing(!failing.isEmpty) }
  }

  /// Reconnects for as long as the engine answers commands. The windows say so
  /// once that has failed for a while, and clear up when a connection lasts.
  ///
  /// `features` is set for the stream that outlives the visible displays. A
  /// window asks for surface frames only after that stream is open, so that
  /// the engine's offer has somewhere to go.
  private func listen(
    route: EngineRoute, subscription: FrameSubscription, as kind: Stream,
    features: Set<String>? = nil
  ) async throws {
    let framesOnly = kind == .frames
    while !Task.isCancelled {
      do {
        // In a launcher this waits for the manager, so not on this actor.
        let stream = try EngineEvents(try await route.connect(.control), frames: subscription)
        defer { stream.close() }
        health[kind, default: StreamHealth()].open(at: .now)
        let recovery = Task {
          do { try await Task.sleep(for: StreamHealth.steady) } catch { return }
          guard !Task.isCancelled else { return }
          health[kind]?.recover()
          setFailing(kind, false)
        }
        defer { recovery.cancel() }
        if let features {
          self.features = features
          for window in windows.values { window.engineAnswered(features) }
        }
        for try await event in stream {
          guard !Task.isCancelled else { return }
          var isSurface = false
          switch event {
          case .replyTooLarge:
            windows.values.first?.present(EngineError.replyTooLarge)
            continue
          case .surfacePool, .surfaceFrame: isSurface = true
          case .frame, .layout, .framesOff: break
          default: if framesOnly { continue }
          }
          for window in windows.values {
            // A surface frame lends its window a slot, hidden or not. The engine
            // may send it on either stream, and the view drops a second copy.
            if framesOnly && !isSurface && window.visibleDisplay == nil { continue }
            do { try window.handle(event) } catch { window.present(error) }
          }
        }
        return
      } catch EngineError.disconnected {
        // A dropped subscriber can reconnect while the VM is still running.
      } catch EngineError.cannotConnect {
        // The listener may be between sockets.
      }
      guard !Task.isCancelled else { return }
      if health[kind, default: StreamHealth()].fail(at: .now) { setFailing(kind, true) }
      try await Task.sleep(for: .milliseconds(150))
      guard let window = windows.values.first else { return }
      _ = try await readFeatures(window.control)
    }
  }

  private func readFeatures(_ control: EngineControl) async throws -> Set<String> {
    do { return try await control.features() }
    catch EngineError.replyTooLarge {
      windows.values.first?.present(EngineError.replyTooLarge)
      return []
    }
  }

  private func report(_ error: Error) {
    guard !Task.isCancelled else { return }
    for window in windows.values { window.present(error) }
  }
}
