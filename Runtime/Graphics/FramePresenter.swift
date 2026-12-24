import Metal
import QuartzCore

/// Draws one mapping's frames into its own layer. Replacing the presenter and
/// layer together means work still queued for an old one can never appear.
///
/// The layer is configured on the main thread before rendering starts. The
/// mutable state below is used only on the view's serial render queue.
final class FramePresenter: @unchecked Sendable {
  let ring: SharedFrameRing
  let layer: CAMetalLayer
  private let commandQueue: any MTLCommandQueue
  /// Frames up to this one were blanked and stay hidden.
  private let blankedThrough: UInt64
  private var presented: UInt64 = 0
  private var staging: [(buffer: any MTLBuffer, commands: (any MTLCommandBuffer)?)] = []

  @MainActor
  init(ring: SharedFrameRing, commandQueue: any MTLCommandQueue, blankedThrough: UInt64 = 0) {
    self.ring = ring
    self.commandQueue = commandQueue
    self.blankedThrough = blankedThrough

    layer = CAMetalLayer()
    layer.device = commandQueue.device
    layer.pixelFormat = .bgra8Unorm
    layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    layer.framebufferOnly = false  // a blit writes the drawable
    layer.isOpaque = true
    layer.drawableSize = CGSize(width: ring.layout.width, height: ring.layout.height)
  }

  /// Presents the newest frame. `force` draws it again even if it was
  /// presented before, for a window that has just become visible.
  /// A skipped drawable reports false to the retry path and has no timing.
  func render(
    force: Bool, onPresented: (@Sendable (Bool) -> Void)? = nil,
    reportTime: (@Sendable (TimeInterval) -> Void)? = nil
  ) {
    let available = ring.publishedSequence
    guard available > blankedThrough, force || available > presented else { return }
    let layout = ring.layout
    // nextDrawable can wait for the compositor. Sample the ring after that
    // wait to avoid spending a frame showing an older guest image.
    guard let drawable = layer.nextDrawable(),
      drawable.texture.width == layout.width, drawable.texture.height == layout.height,
      let slot = freeStagingSlot()
    else {
      onPresented?(false)
      return
    }
    let source = staging[slot].buffer
    let sequence = ring.publishedSequence
    guard ring.copyFrame(sequence, into: source.contents()),
      let commands = commandQueue.makeCommandBuffer(),
      let blit = commands.makeBlitCommandEncoder()
    else {
      onPresented?(false)
      return
    }
    blit.copy(
      from: source, sourceOffset: 0,
      sourceBytesPerRow: layout.bytesPerRow,
      sourceBytesPerImage: layout.bytesPerRow * layout.height,
      sourceSize: MTLSize(width: layout.width, height: layout.height, depth: 1),
      to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
    blit.endEncoding()
    if onPresented != nil || reportTime != nil {
      drawable.addPresentedHandler { displayed in
        let time = displayed.presentedTime
        onPresented?(time > 0)
        if time > 0 { reportTime?(time) }
      }
    }
    commands.present(drawable)
    commands.commit()

    staging[slot].commands = commands
    presented = sequence
  }

  /// A buffer the GPU has finished with, or a new one.
  private func freeStagingSlot() -> Int? {
    let free = staging.firstIndex { entry in
      guard let status = entry.commands?.status else { return true }
      return status == .completed || status == .error
    }
    if let free { return free }
    let length = ring.layout.bytesPerRow * ring.layout.height
    guard let buffer = commandQueue.device.makeBuffer(length: length, options: .storageModeShared)
    else {
      return nil
    }
    staging.append((buffer, nil))
    return staging.count - 1
  }
}
