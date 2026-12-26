import EngineClient
import Foundation
import FrameDisplay

/// The IOSurface path of one window, beside the shared memory ring.
///
/// The window asks the engine for surfaces at startup and on return after a
/// fallback. An engine that does not list both of `SurfaceRequest.features` is never
/// asked. Then no offer is taken and the ring stays the window's only path.
@MainActor
final class WindowSurfaces {
  private var request: SurfaceRequest
  private let frames: FrameDisplayView
  private let control: EngineControl

  /// `control` is the window's own connection. The engine ties a pool to the
  /// connection that asked for it.
  init(window: Int, frames: FrameDisplayView, control: EngineControl) {
    request = SurfaceRequest(window: window)
    self.frames = frames
    self.control = control
  }

  /// The session record exists, so this process holds the display's lock.
  func found(session: UUID) { send(request.found(session: session)) }

  /// The engine answered `features` and the event stream is open.
  func found(features: Set<String>) { send(request.found(features: features)) }

  func visibilityChanged(_ visible: Bool) {
    if visible { frames.willSubscribe() }
    send(request.visibilityChanged(visible: visible, hasSurfaces: frames.hasSurfaces))
  }

  /// An answer of `error` changes nothing. The ring carries on.
  private func send(_ command: SurfaceCommand?) {
    if let command { control.post(.surface(command)) }
  }

  /// An offer of a pool. `onFirstFrame` runs when the pool's first frame is on
  /// screen. The view invalidates touch coordinates when it installs the
  /// imported pool, leaving the old layout usable if import fails.
  func take(_ offer: EngineSurfacePool, onFirstFrame: @escaping @MainActor @Sendable () -> Void) {
    guard let session = request.session(for: offer.id) else { return }
    frames.map(surfacePool: offer, session: session, control: control, onFirstFrame: onFirstFrame)
  }

  /// A published frame lends the window a slot that only the view can give
  /// back. So the view hears of every one, even while the window is hidden.
  func take(_ frame: EngineSurfaceFrame) {
    if request.session(for: frame.id) != nil { frames.signalNewFrame(frame) }
  }
}
