import AppKit
import Metal
import QuartzCore

/// Shows the newest frame of a shared memory frame ring, aspect fitted on black.
///
/// The view knows nothing about how events arrive. The host maps a layout when
/// one is announced, signals each new frame, and blanks or releases it. Nothing
/// is drawn while a static frame remains visible.
@MainActor
public final class FrameDisplayView: NSView {
  private let commandQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
  private let renderQueue = DispatchQueue(
    label: "FrameDisplay.render", qos: .userInteractive, autoreleaseFrequency: .workItem)
  private var presenter: FramePresenter?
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
    show(FramePresenter(ring: ring, commandQueue: commandQueue), keepPicture: true)
    render()
  }

  /// Call for every frame event. Extra, late and coalesced calls are harmless:
  /// the frame counter in shared memory decides what is drawn. Does nothing
  /// while no layout is mapped.
  public func signalNewFrame() {
    render()
  }

  /// Turns black and keeps the mapping. The next frame published after this
  /// call is shown when signalled.
  public func blank() {
    guard let commandQueue, let ring = presenter?.ring else { return }
    show(
      FramePresenter(ring: ring, commandQueue: commandQueue, blankedThrough: ring.publishedSequence)
    )
  }

  /// Turns black and drops the mapping. Memory is unmapped once any render
  /// already under way has finished.
  public func releaseLayout() {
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
    guard let window else { return }
    center.addObserver(
      self, selector: #selector(occlusionChanged(_:)),
      name: NSWindow.didChangeOcclusionStateNotification, object: window)
    render(force: true)
  }

  @objc private func occlusionChanged(_ note: Notification) {
    cancelRetry()
    if window?.occlusionState.contains(.visible) == true { render(force: true) }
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
    guard let presenter else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let visibleLayer, visibleLayer !== presenter.layer {
      fit(visibleLayer, source: visibleLayer.drawableSize)
    }
    let layout = presenter.ring.layout
    fit(presenter.layer, source: CGSize(width: layout.width, height: layout.height))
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
