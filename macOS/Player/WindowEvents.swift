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

  func show(_ window: DisplayWindow) {
    let id = ObjectIdentifier(window)
    guard windows[id] == nil else { return }
    windows[id] = window
    window.setStreamFailing(!failing.isEmpty)
    if events == nil {
      let path = window.controlPath
      events = Task { [control = window.control] in
        do {
          let features = try await control.features()
          try Task.checkCancellation()
          let subscription = FrameSubscription.requesting([], features: features)
          filtered = subscription != .all
          updateFrames(path: path)
          try await listen(path: path, subscription: subscription, as: .events)
        } catch { report(error) }
      }
    }
  }

  func update(_ window: DisplayWindow) -> Bool {
    let id = ObjectIdentifier(window)
    guard windows[id] != nil else { return false }
    if subscriptions.update(id, showing: window.visibleDisplay) {
      updateFrames(path: window.controlPath)
    }
    return filtered
  }

  func close(_ window: DisplayWindow) {
    let id = ObjectIdentifier(window)
    windows[id] = nil
    if subscriptions.update(id, showing: nil) { updateFrames(path: window.controlPath) }
    if windows.isEmpty {
      events?.cancel()
      events = nil
      filtered = false
      health = [:]
      failing = []
    }
  }

  private func updateFrames(path: String) {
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
        try await listen(path: path, subscription: .displays(displays), as: .frames)
      } catch { report(error) }
    }
  }

  private func setFailing(_ stream: Stream, _ value: Bool) {
    if value { failing.insert(stream) } else { failing.remove(stream) }
    for window in windows.values { window.setStreamFailing(!failing.isEmpty) }
  }

  /// Reconnects for as long as the engine answers commands. The windows say so
  /// once that has failed for a while, and clear up when a connection lasts.
  private func listen(path: String, subscription: FrameSubscription, as kind: Stream) async throws {
    let framesOnly = kind == .frames
    while !Task.isCancelled {
      do {
        let stream = try EngineEvents(socketPath: path, frames: subscription)
        defer { stream.close() }
        health[kind, default: StreamHealth()].open(at: .now)
        let recovery = Task {
          do { try await Task.sleep(for: StreamHealth.steady) } catch { return }
          guard !Task.isCancelled else { return }
          health[kind]?.recover()
          setFailing(kind, false)
        }
        defer { recovery.cancel() }
        for try await event in stream {
          guard !Task.isCancelled else { return }
          switch event {
          case .frame, .layout, .framesOff: break
          default: if framesOnly { continue }
          }
          for window in windows.values {
            if framesOnly && window.visibleDisplay == nil { continue }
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
      _ = try await window.control.features()
    }
  }

  private func report(_ error: Error) {
    guard !Task.isCancelled else { return }
    for window in windows.values { window.present(error) }
  }
}
