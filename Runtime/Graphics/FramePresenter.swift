import CoreGraphics
import Foundation
import Metal
import QuartzCore
import Synchronization

/// Draws one mapping's frames into its own layer. Replacing the presenter and
/// layer together means work still queued for an old one can never appear.
///
/// The layer is configured on the main thread before rendering starts. The
/// mutable state below is used only on the view's serial render queue.
final class FramePresenter: @unchecked Sendable {
  let source: FrameSource
  /// Consecutive drawables of the wrong size after which the pool gives up. A
  /// layer owns three drawables, so stale ones can account for three misses in a
  /// row and six cannot be a leftover from an earlier size.
  static let mismatchLimit = 6

  /// Drawables in a row without a presentation time after which the display
  /// counts as one that never reports it. A virtual display does not. That is
  /// half a second at 60 Hz, and a layer still being attached misses only a few.
  static let unreportedLimit = 30

  private let visible = Mutex(false)
  private let unreported = Mutex(0)
  private let ringDraw = Mutex((attempt: UInt64(0), missed: false))
  let layer: CAMetalLayer
  private let commandQueue: any MTLCommandQueue
  /// Frames up to this one were blanked and stay hidden.
  private let blankedThrough: UInt64
  private var presented: UInt64 = 0
  private var mismatches = 0
  /// Tests replace the layer's own drawables.
  private let drawables: (@Sendable () -> (any CAMetalDrawable)?)?
  private var staging: [(buffer: any MTLBuffer, commands: (any MTLCommandBuffer)?)] = []

  @MainActor
  init(
    source: FrameSource, commandQueue: any MTLCommandQueue, blankedThrough: UInt64 = 0,
    drawables: (@Sendable () -> (any CAMetalDrawable)?)? = nil
  ) {
    self.source = source
    self.commandQueue = commandQueue
    self.blankedThrough = blankedThrough
    self.drawables = drawables

    layer = CAMetalLayer()
    layer.device = commandQueue.device
    layer.pixelFormat = .bgra8Unorm
    layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    layer.framebufferOnly = false  // the ring blits into the drawable
    layer.isOpaque = true
    layer.drawableSize = CGSize(width: source.layout.width, height: source.layout.height)
  }

  func setVisible(_ value: Bool) {
    visible.withLock { $0 = value }
  }

  var missedRingFrame: Bool { ringDraw.withLock { $0.missed } }
  var needsRetry: Bool { source.pool?.needsPresentation ?? missedRingFrame }

  enum RingEvent: Sendable {
    case failed
    case completed
    case presented(TimeInterval)
  }

  /// A newer draw supersedes a miss, even if Metal reports it late. A forced
  /// draw can reuse the same sequence, so track each attempt separately.
  func ringOutcome(_ report: @escaping @Sendable (Bool) -> Void) -> @Sendable (RingEvent) -> Void {
    let attempt = ringDraw.withLock { draw in
      draw.attempt &+= 1
      draw.missed = false
      return draw.attempt
    }
    // Either Metal callback can arrive first. Never count a missing host
    // time toward the virtual display threshold if the copy itself failed.
    let progress = Mutex((completed: false, time: TimeInterval?.none, settled: false))
    return { [weak self] event in
      guard let self else { return }
      let displayed = progress.withLock { state -> Bool? in
        guard !state.settled else { return nil }
        switch event {
        case .failed:
          state.settled = true
          return false
        case .completed: state.completed = true
        case .presented(let time): state.time = time
        }
        guard state.completed, let time = state.time else { return nil }
        state.settled = true
        return self.settle(time, sequence: nil)
      }
      guard let displayed else { return }
      if displayed { return report(true) }
      let retry = self.ringDraw.withLock { draw in
        guard draw.attempt == attempt else { return false }
        draw.missed = true
        return true
      }
      if retry { report(false) }
    }
  }

  /// `onPresented` gets false when an attempted draw fails or its drawable
  /// never reaches the screen. A newer ring draw supersedes an earlier miss.
  ///
  /// `tap` gets each frame this call draws, before it is committed. A surface
  /// frame is still lent to the pool then, so the tap reads whole pictures.
  func render(
    force: Bool, onPresented report: (@Sendable (Bool) -> Void)? = nil,
    reportTime: (@Sendable (TimeInterval) -> Void)? = nil,
    tap: (@Sendable (LentFrame) -> Void)? = nil
  ) {
    guard visible.withLock({ $0 }) else { return }
    let ringEvent: (@Sendable (RingEvent) -> Void)?
    switch source {
    case .ring(let ring):
      let available = ring.publishedSequence
      guard available > blankedThrough, available > presented || (force && available == presented)
      else { return }
      ringEvent = report.map(ringOutcome)
    case .surfaces(let pool):
      guard pool.hasFrame else {
        if force { pool.refresh() }
        return
      }
      ringEvent = nil
    }

    func missed() {
      if let ringEvent { ringEvent(.failed) } else { report?(false) }
    }

    // nextDrawable can wait for the compositor. Sample the source again
    // after that wait, including the visibility of the window. It returns nil while a
    // layer is being attached, across Spaces switches and when the compositor is
    // behind. None of those say anything about the pool.
    let next = if let drawables { drawables() } else { layer.nextDrawable() }
    guard let drawable = next, visible.withLock({ $0 }) else {
      missed()
      return
    }
    guard fits(drawable.texture) else {
      mismatches += 1
      if mismatches == Self.mismatchLimit { source.pool?.fail() }
      missed()
      return
    }
    mismatches = 0
    guard let commands = commandQueue.makeCommandBuffer() else {
      source.pool?.fail()
      missed()
      return
    }
    let sequence: UInt64?
    switch source {
    case .ring(let ring):
      sequence = nil
      guard encode(ring, to: drawable.texture, commands: commands, tap: tap) else {
        missed()
        return
      }
    case .surfaces(let pool):
      sequence = pool.encode(to: drawable.texture, commands: commands)
      guard sequence != nil else {
        missed()
        return
      }
      if let tap, let slot = pool.drawnSlot { _ = pool.lend(slot: slot, tap) }
    }
    // The view can hide or replace this layer while we encode. Submit the
    // copy so the GPU returns its slot, without presenting a retired frame.
    guard visible.withLock({ $0 }) else {
      commands.commit()
      missed()
      return
    }
    if report != nil || reportTime != nil || sequence != nil {
      let pool = source.pool
      if let ringEvent {
        // A failed command buffer may never present its drawable.
        commands.addCompletedHandler { buffer in
          ringEvent(buffer.status == .completed ? .completed : .failed)
        }
      }
      drawable.addPresentedHandler { [weak self] displayed in
        let time = displayed.presentedTime
        if let ringEvent {
          ringEvent(.presented(time))
        } else if let self {
          report?(self.settle(time, sequence: sequence))
        } else {
          // The presenter is gone. A blanked view shows the same pool in its next one.
          if time > 0, let sequence { pool?.presented(sequence) }
          report?(time > 0)
        }
        if time > 0 { reportTime?(time) }
      }
    }
    commands.present(drawable)
    commands.commit()
  }

  /// Whether a drawable with this presentation time counts as shown. A pool
  /// hears of it then, and stops asking for that frame again.
  func settle(_ time: TimeInterval, sequence: UInt64?) -> Bool {
    // Every time is counted, so that one real time starts the misses afresh.
    let isShown = countUnreported(time) || time > 0
    if isShown, let sequence { source.pool?.presented(sequence) }
    return isShown
  }

  /// Whether to take the picture as shown although its time never came.
  func countUnreported(_ time: TimeInterval) -> Bool {
    unreported.withLock { count in
      count = time > 0 ? 0 : count + 1
      return count >= Self.unreportedLimit
    }
  }

  private func fits(_ texture: any MTLTexture) -> Bool {
    if let pool = source.pool { return pool.accepts(texture) }
    return texture.width == source.layout.width && texture.height == source.layout.height
  }

  private func encode(
    _ ring: SharedFrameRing, to target: any MTLTexture, commands: any MTLCommandBuffer,
    tap: (@Sendable (LentFrame) -> Void)?
  ) -> Bool {
    guard let slot = freeStagingSlot() else { return false }
    let source = staging[slot].buffer
    let layout = ring.layout
    let sequence = ring.publishedSequence
    guard sequence > blankedThrough, sequence >= presented,
      ring.copyFrame(sequence, into: source.contents()),
      let blit = commands.makeBlitCommandEncoder()
    else { return false }
    blit.copy(
      from: source, sourceOffset: 0,
      sourceBytesPerRow: layout.bytesPerRow,
      sourceBytesPerImage: layout.bytesPerRow * layout.height,
      sourceSize: MTLSize(width: layout.width, height: layout.height, depth: 1),
      to: target, destinationSlice: 0, destinationLevel: 0,
      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
    blit.endEncoding()
    // The staging buffer holds the whole frame as opaque BGRA until the GPU is done with it.
    tap?(
      LentFrame(
        pixels: source.contents(), width: layout.width, height: layout.height,
        bytesPerRow: layout.bytesPerRow, time: CACurrentMediaTime()))
    staging[slot].commands = commands
    presented = sequence
    return true
  }

  /// A buffer the GPU has finished with, or a new one.
  private func freeStagingSlot() -> Int? {
    let free = staging.firstIndex { entry in
      guard let status = entry.commands?.status else { return true }
      return status == .completed || status == .error
    }
    if let free { return free }
    let length = source.layout.bytesPerRow * source.layout.height
    guard let buffer = commandQueue.device.makeBuffer(length: length, options: .storageModeShared)
    else {
      return nil
    }
    staging.append((buffer, nil))
    return staging.count - 1
  }
}
