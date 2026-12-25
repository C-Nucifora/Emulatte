import AppKit
import EngineClient
import FrameDisplay
import QuartzCore

func windowTrace(_ message: String) {
  FileHandle.standardError.write(Data("SurfaceProbe: \(message)\n".utf8))
}

/// The view can reveal a layer even on displays that never report host
/// times. Wait for both callbacks, in either order, for this exact pool.
@MainActor
private final class Presentation {
  private var visible = false
  private var timed = false
  private var advance: (() -> Void)?

  init(_ advance: @escaping () -> Void) {
    self.advance = advance
  }

  func revealed() {
    visible = true
    check()
  }

  func presented() {
    timed = true
    check()
  }

  private func check() {
    guard visible, timed, let advance else { return }
    self.advance = nil
    advance()
  }
}

@MainActor
func runWindowConsumer(session: UUID, window: UInt64) -> Never {
  alarm(30)
  let app = NSApplication.shared
  app.setActivationPolicy(.regular)
  Task {
    do {
      try await consume(session: session, window: window, mode: .window)
      exit(0)
    } catch {
      fatalError("Window consumer failed: \(error)")
    }
  }
  app.run()
  fatalError("AppKit stopped before the window check finished")
}

@MainActor
func checkWindow(
  session: UUID, window: UInt64, control: EngineControl, reader: inout EngineEvents.Iterator
) async throws {
  guard !NSScreen.screens.isEmpty else { fatalError("No screen for the window check") }
  let initial = CGSize(width: 640, height: 400)
  let resized = CGSize(width: 480, height: 480)
  let view = FrameDisplayView(frame: CGRect(origin: .zero, size: initial))
  let host = NSWindow(
    contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered,
    defer: false)
  host.isReleasedWhenClosed = false
  host.title = "SurfaceProbe"
  host.contentView = view
  host.center()
  host.makeKeyAndOrderFront(nil)
  NSApp.activate()
  windowTrace("opened window \(host.windowNumber), visible \(host.isVisible)")

  func newestLayer() -> CAMetalLayer {
    guard let layer = view.layer?.sublayers?.last as? CAMetalLayer else {
      fatalError("Missing Metal layer")
    }
    return layer
  }

  func visible(_ layer: CAMetalLayer) -> Bool {
    host.isVisible && host.occlusionState.contains(.visible) && view.window === host
      && !view.isHiddenOrHasHiddenAncestor && layer.superlayer === view.layer
      && !layer.isHidden && layer.isOpaque && !layer.frame.isEmpty
  }

  var shown: CAMetalLayer?
  var previous: CAMetalLayer?
  var current: EngineSurfacePool?
  var presentation: Presentation?
  var sequence: UInt64 = 0
  while let event = try await reader.next() {
    switch event {
    case .surfacePool(let offer):
      let first = current == nil
      let size = first ? initial : resized
      precondition(offer.id.window == window && offer.id.generation == (first ? 1 : 2))
      precondition(CGSize(width: offer.width, height: offer.height) == size)
      precondition(first || (previous == nil && shown != nil && current?.id.pool != offer.id.pool))
      previous = shown
      shown = nil
      current = offer
      sequence = 0
      let proof = Presentation {
        precondition(current == offer)
        view.onPresentation = nil
        windowTrace("generation \(offer.id.generation) presented with a Metal host time")
        if first {
          host.setContentSize(resized)
          precondition(view.bounds.size == resized && visible(newestLayer()))
          control.post(.display(Int(window), width: 480, height: 480))
        } else {
          precondition(previous?.isHidden == true)
          control.post(.displayOff(Int(window)))
        }
      }
      presentation = proof
      view.map(surfacePool: offer, session: session, control: control) {
        let layer = newestLayer()
        precondition(current == offer && shown == nil && sequence > 0)
        precondition(view.hasSurfaces && visible(layer) && layer.drawableSize == size)
        shown = layer
        windowTrace("generation \(offer.id.generation) layer visible after frame \(sequence)")
        proof.revealed()
      }
    case .surfaceFrame(let frame):
      precondition(frame.id == current?.id && frame.sequence > sequence)
      if sequence == 0, let presentation {
        windowTrace(
          "generation \(frame.id.generation) first frame, occlusion \(host.occlusionState.rawValue)"
        )
        view.onPresentation = { time in
          if time > 0 { Task { @MainActor in presentation.presented() } }
        }
      }
      sequence = frame.sequence
      if let previous, shown == nil {
        // Acceptance installed a new presenter, but it has no picture yet.
        let next = newestLayer()
        precondition(visible(previous) && next !== previous && !next.isOpaque)
      }
      view.signalNewFrame(frame)
    case .paused:
      windowTrace("waiting for layer detachment")
      guard let previous, let shown else { fatalError("Missing first-frame callback") }
      while previous.superlayer != nil { try await Task.sleep(for: .milliseconds(5)) }
      precondition(visible(shown) && view.hasSurfaces)
      view.onFirstFrame = nil
      view.releaseLayout()
      precondition(shown.isHidden && !view.hasSurfaces)
      host.close()
      host.contentView = nil
      while shown.superlayer != nil { try await Task.sleep(for: .milliseconds(5)) }
      precondition(!host.isVisible && view.window == nil)
      windowTrace("window closed")
      return
    default:
      fatalError("Expected IOSurface events, got \(event)")
    }
  }
  fatalError("Window event stream ended early")
}
