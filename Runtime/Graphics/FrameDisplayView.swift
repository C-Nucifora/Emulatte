import AppKit
import EngineClient
import Metal
import QuartzCore

/// Only a stream whose pixels Android has already redacted may implement this.
/// A display flag received on another connection cannot vouch for a frame.
@MainActor
package protocol AndroidRedactedFrames: AnyObject, Sendable {
  func lendStill(_ body: @escaping @Sendable (LentFrame?) -> Void)
  var onFrame: (@Sendable (LentFrame) -> Void)? { get set }
}

/// Shows the newest ring or IOSurface frame, aspect fitted on black.
///
/// The view knows nothing about how events arrive. The host maps a layout when
/// one is announced, signals each new frame, and blanks or releases it. Nothing
/// is drawn while a static frame remains visible.
@MainActor
public final class FrameDisplayView: NSView {
  /// Carries a command to the producer and reports its answer.
  typealias SurfacePost = @Sendable (SurfaceCommand, EngineControl.Completion?) -> Void
  /// Fetches an offer's surfaces. Blocks, so it runs on a thread of its own.
  typealias SurfaceImport =
    @Sendable (any MTLDevice, @escaping @Sendable (SurfaceCommand) -> Void) throws -> SurfaceFrames

  private let commandQueue: (any MTLCommandQueue)?
  private let renderQueue = DispatchQueue(
    label: "FrameDisplay.render", qos: .userInteractive, autoreleaseFrequency: .workItem)
  private(set) var presenter: FramePresenter?
  /// An offer whose surfaces are still on their way. Until they arrive, the
  /// presenter keeps whatever it was showing.
  private var connecting: SurfaceGeneration?
  /// Offers whose surfaces are being fetched, wanted or not. The producer hands
  /// a pool over once, so an offer it repeats meanwhile waits for the same fetch.
  private(set) var fetching: [SurfaceGeneration] = []
  private var active: SurfaceGeneration? { presenter?.source.pool?.id }
  /// Whether a surface pool shows this view's frames or is on its way. The host
  /// keeps such a view mapped while its window is hidden. The pool's frames
  /// keep arriving then, and only this view can give their slots back.
  public var hasSurfaces: Bool { active != nil || connecting != nil }
  /// How long the active pool survives a rejected release or refresh. The engine
  /// rejects them once it has replaced a pool, and the offer that says so comes
  /// on another socket. A second is ample for that and short for a stuck window.
  var retirementGrace = Duration.seconds(1)
  // Tests can hold a rejected release and observe the decision after the wait.
  var retirementForTesting: (wait: @MainActor () async -> Void, finished: @MainActor () -> Void)?
  /// The ring that the active pool replaced, if it had the same layout, and the
  /// host's callback for it. Kept until the pool's first frame is on screen. The
  /// producer has given its memory up by then, and announces a new ring after a
  /// fallback.
  private var fallbackRing: SharedFrameRing?
  private var fallbackFirstFrame: (() -> Void)?
  // A previous generation can stay visible while the replacement is empty.
  // Keep only its layer. The ring and staging buffers can be released.
  private var visibleLayer: CAMetalLayer?
  private var visibleSize = CGSize.zero
  private var retry: PresentationRetry?
  var retryLink: CADisplayLink? { retry?.link }
  private var observation: PresentationObservation?
  /// A new presenter has taken over. An offer still in flight or refused
  /// by the importer leaves the current picture and its coordinates usable.
  public var onLayoutInstalled: (() -> Void)?
  public var onFirstFrame: (() -> Void)?

  /// Receives Metal's host time in seconds for each drawable shown by the
  /// current presenter. Runs on Metal's callback thread. Set to nil to stop.
  public var onPresentation: (@Sendable (TimeInterval) -> Void)? {
    didSet { observation = onPresentation.map(PresentationObservation.init) }
  }

  public override convenience init(frame frameRect: NSRect) {
    self.init(
      frame: frameRect, commandQueue: MTLCreateSystemDefaultDevice()?.makeCommandQueue())
  }

  init(frame frameRect: NSRect, commandQueue: (any MTLCommandQueue)?) {
    self.commandQueue = commandQueue
    super.init(frame: frameRect)
    setUpLayer()
  }

  public required init?(coder: NSCoder) {
    commandQueue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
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
    // Rule 22 of SurfaceProtocol: a ring layout for a display with an accepted
    // pool means the pool ended, unless the line was on its way before the
    // accept. The producer cannot tell which the view saw, so a view that
    // leaves a pool for a ring always says so. For an ended pool it changes nothing.
    presenter?.source.pool?.fail()
    connecting = nil
    fallbackRing = ring
    fallbackFirstFrame = nil
    show(FramePresenter(source: .ring(ring), commandQueue: commandQueue), keepPicture: true)
    onLayoutInstalled?()
    render()
  }

  /// Forward offers for this window in event order. A slow broker must
  /// neither block AppKit nor replace a layout announced in the meantime.
  public func map(
    surfacePool offer: EngineSurfacePool, session: UUID, control: EngineControl,
    onFirstFrame: (@MainActor @Sendable () -> Void)? = nil
  ) {
    connect(
      offer, onFirstFrame: onFirstFrame, post: { control.post(.surface($0), completion: $1) }
    ) { device, send in
      guard let producer = control.peer else { throw FrameDisplayError.invalidLayout }
      return try SurfaceFrames.connect(
        offer, session: session, producer: producer, device: device, send: send)
    }
  }

  func connect(
    _ offer: EngineSurfacePool, onFirstFrame: (@MainActor @Sendable () -> Void)? = nil,
    post: @escaping SurfacePost, using importer: @escaping SurfaceImport
  ) {
    let id = offer.id
    guard connecting != id, active != id else { return }
    // Without an answer the producer would hold the surfaces and wait.
    guard let commandQueue else { return post(.fallback(id), nil) }
    connecting = id
    // A new event stream repeats an open offer, after the ring's layout.
    guard !fetching.contains(id) else { return }
    fetching.append(id)
    let send: @Sendable (SurfaceCommand) -> Void = { [weak self] command in
      if case .fallback = command {
        post(command, nil)
        Task { @MainActor in self?.fallback(from: id) }
        return
      }
      post(command) { [weak self] result in
        guard case .failure(let error) = result else { return }
        Task { @MainActor in self?.failed(command, of: id, error: error, post: post) }
      }
    }
    let device = SurfaceDevice(device: commandQueue.device)
    Thread.detachNewThread { [weak self] in
      let frames = autoreleasepool { try? importer(device.device, send) }
      Task { @MainActor in
        guard let self else { return }
        self.fetching.removeAll { $0 == id }
        guard self.connecting == id else {
          // A ring layout or a newer offer overtook this one. The producer took
          // it back itself then. A fallback now would take back the offer that
          // followed as well, and could go on doing so with each next one.
          frames?.discardPending(retiring: true)
          return
        }
        self.connecting = nil
        // The active pool, if there is one, carries on. Only this offer failed.
        guard let frames else { return post(.fallback(id), nil) }
        self.install(frames)
        if let onFirstFrame { self.onFirstFrame = { onFirstFrame() } }
        send(.accept(id))
      }
    }
  }

  func install(_ frames: SurfaceFrames) {
    guard let commandQueue else { return }
    connecting = nil
    let layout = frames.layout
    if active == nil, let ring = fallbackRing, ring.layout.generation == layout.generation,
      ring.layout.width == layout.width, ring.layout.height == layout.height
    {
      fallbackFirstFrame = onFirstFrame
    } else {
      fallbackRing = nil
      fallbackFirstFrame = nil
    }
    show(FramePresenter(source: .surfaces(frames), commandQueue: commandQueue), keepPicture: true)
    onLayoutInstalled?()
  }

  func fallback(from id: SurfaceGeneration) {
    guard active == id, let commandQueue else { return }
    // The pool's callback describes a picture that is not coming any more.
    onFirstFrame = fallbackFirstFrame
    // The old ring may still contain an image older than the last blit.
    // Wait for a fresh publication or the engine's replacement layout.
    let next = fallbackRing.map {
      FramePresenter(
        source: .ring($0), commandQueue: commandQueue, blankedThrough: $0.publishedSequence)
    }
    show(next, keepPicture: true)
  }

  /// The producer refused a command or the connection ended. A late answer for
  /// a pool that has been replaced means nothing.
  private func failed(
    _ command: SurfaceCommand, of id: SurfaceGeneration, error: EngineError,
    post: @escaping SurfacePost
  ) {
    guard active == id else { return }
    if case .rejected = error, command != .accept(id) {
      Task { [weak self, retirementGrace, retirementForTesting] in
        defer { retirementForTesting?.finished() }
        if let retirementForTesting {
          await retirementForTesting.wait()
        } else {
          try? await Task.sleep(for: retirementGrace)
        }
        // An offer on its way settles the question, whichever way it ends.
        guard let self, self.active == id, self.connecting == nil else { return }
        self.fallback(from: id)
        post(.fallback(id), nil)
      }
      return
    }
    fallback(from: id)
    post(.fallback(id), nil)
  }

  public func signalNewFrame() {
    if case .ring = presenter?.source { render() }
  }

  /// Forward every lease, even while occluded. Only the newest waits for a draw.
  public func signalNewFrame(_ frame: EngineSurfaceFrame) {
    if case .surfaces(let pool) = presenter?.source, pool.publish(frame) { render() }
  }

  /// Both transports carry the full panel, including protected pixels. Keep
  /// their readers inside the renderer. A new source must make its own choice.
  package var captureSource: (any AndroidRedactedFrames)? {
    switch presenter?.source {
    case nil, .ring, .surfaces: nil
    }
  }

  /// Renderer tap. Never expose the panel to capture clients.
  var onFrame: (@Sendable (LentFrame) -> Void)?

  /// An immediate read never borrows a slot the producer owns again.
  func lendNewestFrame(_ body: @escaping @Sendable (LentFrame?) -> Void) {
    let source = presenter?.source
    renderQueue.async {
      if source?.lendNewest({ body($0) }) != true { body(nil) }
    }
  }

  /// How long `lendStill` waits for a frame. The producer answers a refresh
  /// within a refresh or two of the display.
  var stillPatience = Duration.milliseconds(250)
  private var stills: [StillRequest] = []
  private final class Hidden: Sendable {}
  private var hiddenInterval: Hidden?

  /// Pin before queuing the read. Otherwise a draw could return the slot while
  /// the reader waited. If the producer owns it again, ask for a fresh loan.
  func lendStill(_ body: @escaping @Sendable (LentFrame?) -> Void) {
    guard let pool = presenter?.source.pool else { return lendNewestFrame(body) }
    if let pin = pool.pinNewest() {
      renderQueue.async {
        if !pin.lend({ body($0) }) { body(nil) }
      }
      return
    }
    guard isOnScreen else { return lendHiddenFrame(of: pool, body) }
    let request = StillRequest(body)
    stills.append(request)
    pool.requestPicture()
    render()
    Task { [weak self, stillPatience] in
      try? await Task.sleep(for: stillPatience)
      guard let self else { return request.answer(nil) }
      self.stills.removeAll { $0 === request }
      // Silence does not prove that a visible slot is safe to read.
      if request.isOpen { self.lendNewestFrame { request.answer($0) } }
    }
  }

  /// Rule 20 stops writes while unsubscribed. Discard the copy if the window
  /// came back or changed layouts while we were making it.
  private func lendHiddenFrame(
    of pool: SurfaceFrames, _ body: @escaping @Sendable (LentFrame?) -> Void
  ) {
    guard let interval = hiddenInterval else { return renderQueue.async { body(nil) } }
    renderQueue.async { [weak interval] in
      guard interval != nil, let slot = pool.drawnSlot else { return body(nil) }
      var copy: FrameSnapshot?
      _ = pool.lend(slot: slot) { copy = FrameSnapshot($0) }
      guard interval != nil, let copy else { return body(nil) }
      copy.lend(body)
    }
  }

  /// A hidden view can still have a live stream, for example on an engine
  /// without display filtering. Only the host knows when it dropped the last
  /// subscription for this display.
  package func didUnsubscribe() { hiddenInterval = Hidden() }

  /// Called before the host reopens the event stream for this display.
  package func willSubscribe() { hiddenInterval = nil }

  /// The newest frame in the display's own pixels, for renderer checks.
  func snapshot() -> NSImage? {
    guard let image = presenter?.source.snapshot() else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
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
    connecting = nil
    fallbackRing = nil
    fallbackFirstFrame = nil
    show(nil)
  }

  /// Lets go of the layout and leaves its last picture in place until the next
  /// one draws. For a window that stops watching its display for a while.
  public func releaseLayoutKeepingPicture() {
    connecting = nil
    fallbackRing = nil
    fallbackFirstFrame = nil
    show(nil, keepPicture: true)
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
    retryLink?.isPaused = true
  }

  func retryPresentation() {
    cancelRetry()
    if isOnScreen { render(force: true, retrying: true) }
  }

  private func setUpLayer() {
    let background = CALayer()
    background.backgroundColor = CGColor(gray: 0, alpha: 1)
    // Assigned before `wantsLayer`, so the view hosts this layer.
    layer = background
    wantsLayer = true
  }

  private func show(_ next: FramePresenter?, keepPicture: Bool = false) {
    presenter?.setVisible(false)
    hiddenInterval = nil
    if !stills.isEmpty {
      let outstanding = stills
      stills.removeAll()
      renderQueue.async { for request in outstanding { request.answer(nil) } }
    }
    cancelRetry()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let previous = presenter?.layer, previous !== visibleLayer { retire(previous) }
    if !keepPicture, let previous = visibleLayer {
      retire(previous)
      visibleLayer = nil
    }
    // Blanking can reuse the same ring and layout generation. Give every
    // presenter its own observation, even when the old layer stays visible.
    observation = onPresentation.map(PresentationObservation.init)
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

  /// Blank immediately. A draw that already passed the visibility check can
  /// still submit to this layer. Let it finish submitting before detaching it.
  private func retire(_ layer: CAMetalLayer) {
    layer.isHidden = true
    let detach: @MainActor @Sendable () -> Void = {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.removeFromSuperlayer()
      CATransaction.commit()
    }
    renderQueue.async { DispatchQueue.main.async { detach() } }
  }

  /// Whether anybody can see this view. Tests replace it.
  var visibility: (() -> Bool)?
  private var isOnScreen: Bool {
    visibility?()
      ?? (window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor)
  }

  private func render(force: Bool = false, retrying: Bool = false) {
    guard let presenter else { return }
    let visible = isOnScreen
    presenter.setVisible(visible)
    guard visible else { return }
    hiddenInterval = nil
    let isShown = visibleLayer === presenter.layer
    let outcome: @Sendable (Bool) -> Void = { [weak self, weak presenter] displayed in
      // Once the layer is visible, only misses need the main thread.
      guard !displayed || !isShown else { return }
      Task { @MainActor in
        guard let self, let presenter else { return }
        if !displayed, !presenter.needsRetry { return }
        self.presentation(of: presenter, displayed: displayed)
      }
    }
    let report = observation?.report
    var tap = onFrame
    let open = stills.filter(\.isOpen)
    if !open.isEmpty {
      tap = { [onFrame] frame in
        onFrame?(frame)
        for still in open { still.answer(frame) }
      }
    }
    // The view owns the presenter. A draw still queued when it is replaced
    // must not wait for a drawable or copy a frame nobody will see.
    renderQueue.async { [weak presenter, tap] in
      guard let presenter else { return }
      // A normal draw can overtake the display link on this queue.
      if retrying, !presenter.needsRetry { return }
      presenter.render(force: force, onPresented: outcome, reportTime: report, tap: tap)
    }
  }

  func presentation(of source: FramePresenter, displayed: Bool) {
    guard source === presenter else { return }
    let isFirst = visibleLayer !== source.layer
    guard displayed else {
      // The engine skips identical pixels. Any miss can be the last frame.
      guard isOnScreen else { return }
      if retry == nil { retry = PresentationRetry(view: self) }
      retryLink?.isPaused = false
      return
    }
    guard isFirst else { return }
    if source.source.pool != nil {
      fallbackRing = nil
      fallbackFirstFrame = nil
    }
    // The first success can arrive after a later frame has already missed.
    if !source.needsRetry { cancelRetry() }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let previous = visibleLayer { retire(previous) }
    source.layer.isOpaque = true
    visibleLayer = source.layer
    visibleSize = CGSize(width: source.source.layout.width, height: source.source.layout.height)
    CATransaction.commit()
    onFirstFrame?()
  }

  /// The drawable keeps the source's size; Core Animation scales it to this
  /// frame, so resizing needs no new frame.
  ///
  /// `FramePresenter` sets the drawable size once, before it draws. From then on
  /// the render queue may be waiting in `nextDrawable`, so the main thread must
  /// not write it, even with the same value.
  private func fitVideo() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let visibleLayer, visibleLayer !== presenter?.layer {
      fit(visibleLayer, source: visibleSize)
    }
    if let presenter {
      let layout = presenter.source.layout
      fit(presenter.layer, source: CGSize(width: layout.width, height: layout.height))
    }
    CATransaction.commit()
  }

  private func fit(_ layer: CAMetalLayer, source: CGSize) {
    guard source.width > 0, source.height > 0, bounds.width.isFinite, bounds.height.isFinite
    else { return }
    let scale = min(bounds.width / source.width, bounds.height / source.height)
    let size = CGSize(width: source.width * scale, height: source.height * scale)
    guard size.width.isFinite, size.height.isFinite else { return }
    layer.frame = CGRect(
      x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
      width: size.width, height: size.height)
  }
}

/// A display link retains its target. Keep the view out of that cycle so a
/// paused link goes away with its view, even if it never ticks again.
private final class PresentationRetry {
  @MainActor private final class Target: NSObject {
    weak var view: FrameDisplayView?
    @objc func tick(_ sender: CADisplayLink) { view?.retryPresentation() }
  }

  let link: CADisplayLink

  @MainActor init(view: FrameDisplayView) {
    let target = Target()
    target.view = view
    link = view.displayLink(target: target, selector: #selector(Target.tick(_:)))
    link.add(to: .main, forMode: .common)
  }

  deinit { link.invalidate() }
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
