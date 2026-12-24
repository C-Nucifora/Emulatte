import AppKit
import EngineClient
import Metal
import QuartzCore

/// Shows the newest ring or IOSurface frame, aspect fitted on black.
///
/// The view knows nothing about how events arrive. The host maps a layout when
/// one is announced, signals each new frame, and blanks or releases it. Nothing
/// is drawn while a static frame remains visible.
@MainActor
public final class FrameDisplayView: NSView {
  private let commandQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
  private let renderQueue = DispatchQueue(
    label: "FrameDisplay.render", qos: .userInteractive, autoreleaseFrequency: .workItem)
  private(set) var presenter: FramePresenter?
  private var offered: SurfaceGeneration?
  private var fallbackRing: SharedFrameRing?
  // A previous generation can stay visible while the replacement is empty.
  // Keep only its layer. The ring and staging buffers can be released.
  private var visibleLayer: CAMetalLayer?
  private var retry: CADisplayLink?
  private var observation: PresentationObservation?
  public var onFirstFrame: (() -> Void)?

  /// Receives Metal's host time in seconds for each drawable shown by the
  /// current presenter. Runs on Metal's callback thread. Set to nil to stop.
  public var onPresentation: (@Sendable (TimeInterval) -> Void)? {
    didSet { observation = onPresentation.map(PresentationObservation.init) }
  }

  public override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    setUpLayer()
  }

  public required init?(coder: NSCoder) {
    super.init(coder: coder)
    setUpLayer()
  }

  /// Maps a layout and shows its newest frame, if it has one. On error the
  /// previous layout and picture are left as they were.
  ///
  /// - Parameters:
  ///   - sharedMemoryName: the POSIX name, such as `/avo.123.0.1`, without
  ///     the event's `shm:` prefix.
  ///   - layout: what the announcement said; the header must match it.
  public func map(sharedMemoryName: String, layout: FrameLayout) throws {
    guard let commandQueue else { throw FrameDisplayError.metalUnavailable }
    let ring = try SharedFrameRing(name: sharedMemoryName, layout: layout)
    offered = nil
    fallbackRing = ring
    show(FramePresenter(source: .ring(ring), commandQueue: commandQueue), keepPicture: true)
    render()
  }

  /// Forward offers for this window in event order. A slow broker must
  /// neither block AppKit nor replace a layout announced in the meantime.
  public func map(
    surfacePool offer: EngineSurfacePool, session: UUID, control: EngineControl,
    onFirstFrame: (@MainActor @Sendable () -> Void)? = nil
  ) {
    guard offered != offer.id, let commandQueue else { return }
    offered = offer.id
    let send: @Sendable (SurfaceCommand) -> Void = { [weak self] command in
      if case .fallback = command {
        Task { @MainActor in self?.fallback(from: offer.id) }
        control.post(.surface(command))
      } else {
        control.post(.surface(command)) { [weak self] result in
          if case .failure = result {
            Task { @MainActor in
              guard let self, self.offered == offer.id else { return }
              self.fallback(from: offer.id)
              control.post(.surface(.fallback(offer.id)))
            }
          }
        }
      }
    }
    let device = SurfaceDevice(device: commandQueue.device)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let frames = try? SurfaceFrames.connect(
        offer, session: session, device: device.device, send: send)
      Task { @MainActor in
        guard let self, self.offered == offer.id else { return }
        guard let frames else { return send(.fallback(offer.id)) }
        if let onFirstFrame { self.onFirstFrame = { onFirstFrame() } }
        self.install(frames)
        send(.accept(offer.id))
      }
    }
  }

  func install(_ frames: SurfaceFrames) {
    guard let commandQueue else { return }
    offered = frames.id
    if presenter?.source.pool != nil || fallbackRing?.layout.generation != frames.id.generation
      || fallbackRing?.layout.width != frames.layout.width
      || fallbackRing?.layout.height != frames.layout.height
    {
      fallbackRing = nil
    }
    show(FramePresenter(source: .surfaces(frames), commandQueue: commandQueue), keepPicture: true)
  }

  func fallback(from id: SurfaceGeneration) {
    guard offered == id, let commandQueue else { return }
    offered = nil
    guard case .surfaces = presenter?.source else { return }
    // The old ring may still contain an image older than the last blit.
    // Wait for a fresh publication or the engine's replacement layout.
    let next = fallbackRing.map {
      FramePresenter(
        source: .ring($0), commandQueue: commandQueue, blankedThrough: $0.publishedSequence)
    }
    show(next, keepPicture: true)
  }

  public func signalNewFrame() {
    if case .ring = presenter?.source { render() }
  }

  /// Forward every lease, even while occluded. Only the newest waits for a draw.
  public func signalNewFrame(_ frame: EngineSurfaceFrame) {
    if case .surfaces(let pool) = presenter?.source, pool.publish(frame) { render() }
  }

  public func blank() {
    guard let commandQueue, let source = presenter?.source else { return show(nil) }
    let through: UInt64
    switch source {
    case .ring(let ring): through = ring.publishedSequence
    case .surfaces(let frames):
      frames.discardPending(retiring: false)
      through = 0
    }
    show(FramePresenter(source: source, commandQueue: commandQueue, blankedThrough: through))
  }

  public func releaseLayout() {
    offered = nil
    fallbackRing = nil
    show(nil)
  }

  public override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    fitVideo()
  }

  public override func layout() {
    super.layout()
    fitVideo()
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    cancelRetry()
    let center = NotificationCenter.default
    center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
    presenter?.setVisible(false)
    guard let window else { return }
    center.addObserver(
      self, selector: #selector(occlusionChanged(_:)),
      name: NSWindow.didChangeOcclusionStateNotification, object: window)
    render(force: true)
  }

  public override func viewDidHide() {
    super.viewDidHide()
    cancelRetry()
    presenter?.setVisible(false)
  }

  public override func viewDidUnhide() {
    super.viewDidUnhide()
    render(force: true)
  }

  @objc private func occlusionChanged(_ note: Notification) {
    cancelRetry()
    render(force: true)
  }

  private func cancelRetry() {
    retry?.invalidate()
    retry = nil
  }

  @objc private func retryFirstFrame(_ link: CADisplayLink) {
    guard link === retry else { return }
    cancelRetry()
    if window?.occlusionState.contains(.visible) == true { render(force: true) }
  }

  private func setUpLayer() {
    let background = CALayer()
    background.backgroundColor = CGColor(gray: 0, alpha: 1)
    // Assigned before `wantsLayer`, so the view hosts this layer.
    layer = background
    wantsLayer = true
  }

  private func show(_ next: FramePresenter?, keepPicture: Bool = false) {
    cancelRetry()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if !keepPicture {
      visibleLayer?.removeFromSuperlayer()
      visibleLayer = nil
    }
    if presenter?.layer !== visibleLayer { presenter?.layer.removeFromSuperlayer() }
    // Blanking can reuse the same ring and layout generation. Give every
    // presenter its own observation, even when the old layer stays visible.
    observation = onPresentation.map(PresentationObservation.init)
    presenter?.setVisible(false)
    if let old = presenter?.source.pool, old !== next?.source.pool {
      old.discardPending(retiring: true)
    }
    presenter = next
    if let next {
      next.layer.isOpaque = visibleLayer == nil
      layer?.addSublayer(next.layer)
    }
    fitVideo()
    CATransaction.commit()
  }

  private func render(force: Bool = false) {
    guard let presenter else { return }
    let visible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
    presenter.setVisible(visible)
    guard visible else { return }
    let first: (@Sendable (Bool) -> Void)?
    if visibleLayer === presenter.layer {
      first = nil
    } else {
      first = { [weak self, weak presenter] displayed in
        Task { @MainActor in
          guard let self, let presenter else { return }
          self.firstPresentation(of: presenter, displayed: displayed)
        }
      }
    }
    let report = observation?.report
    // The view owns the presenter. A draw still queued when it is replaced
    // must not wait for a drawable or copy a frame nobody will see.
    renderQueue.async { [weak presenter] in
      presenter?.render(force: force, onPresented: first, reportTime: report)
    }
  }

  private func firstPresentation(of source: FramePresenter, displayed: Bool) {
    guard source === presenter, visibleLayer !== source.layer else { return }
    guard displayed else {
      // A new layer can miss its first presentation while Core Animation is
      // attaching it. A static app may never send a second frame.
      guard retry == nil, window?.occlusionState.contains(.visible) == true else { return }
      let link = displayLink(target: self, selector: #selector(retryFirstFrame(_:)))
      retry = link
      link.add(to: .main, forMode: .common)
      return
    }
    cancelRetry()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    visibleLayer?.removeFromSuperlayer()
    source.layer.isOpaque = true
    visibleLayer = source.layer
    CATransaction.commit()
    onFirstFrame?()
  }

  /// The drawable keeps the source's size; Core Animation scales it to this
  /// frame, so resizing needs no new frame.
  private func fitVideo() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let visibleLayer, visibleLayer !== presenter?.layer {
      fit(visibleLayer, source: visibleLayer.drawableSize)
    }
    if let presenter {
      let layout = presenter.source.layout
      fit(presenter.layer, source: CGSize(width: layout.width, height: layout.height))
    }
    CATransaction.commit()
  }

  private func fit(_ layer: CAMetalLayer, source: CGSize) {
    guard source.width > 0, source.height > 0 else { return }
    let scale = min(bounds.width / source.width, bounds.height / source.height)
    let size = CGSize(width: source.width * scale, height: source.height * scale)
    layer.frame = CGRect(
      x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
      width: size.width, height: size.height)
    layer.drawableSize = source
  }
}

/// Only the view owns the token. Queued draws and late Metal callbacks
/// cannot keep an observation alive after the view replaces it.
private struct PresentationObservation {
  private final class Token: Sendable {}
  private let token = Token()
  let report: @Sendable (TimeInterval) -> Void

  init(_ handler: @escaping @Sendable (TimeInterval) -> Void) {
    report = { [weak token] time in
      if token != nil { handler(time) }
    }
  }
}

// Metal devices are thread safe. Importing handles can wait for a peer.
private struct SurfaceDevice: @unchecked Sendable {
  let device: any MTLDevice
}
