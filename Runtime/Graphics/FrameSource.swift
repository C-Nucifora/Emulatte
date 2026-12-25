import EngineClient
import FrameMemory
import IOSurface
import Metal
import Synchronization

enum FrameSource: Sendable {
  case ring(SharedFrameRing)
  case surfaces(SurfaceFrames)

  var pool: SurfaceFrames? {
    if case .surfaces(let pool) = self { return pool }
    return nil
  }

  var layout: FrameLayout {
    switch self {
    case .ring(let ring): ring.layout
    case .surfaces(let frames): frames.layout
    }
  }
}

/// One reader per pool. The event thread replaces pending work, the render
/// queue claims it, and Metal returns the slot from its completion callback.
package final class SurfaceFrames: @unchecked Sendable {
  private struct State {
    var newest: UInt64 = 0
    /// The newest frame that Metal reported on screen.
    var shown: UInt64 = 0
    var pending: EngineSurfaceFrame?
    /// The slot of the last frame handed to Metal.
    var drawn: EngineSurfaceFrame?
    var lastSequence: [UInt64] = [0, 0, 0]
    /// One owner while pending or drawing, plus one for each still in progress.
    var readers = [0, 0, 0]
    var blanked = false
    var retired = false
  }

  let id: SurfaceGeneration
  let layout: FrameLayout
  // The texture array is immutable. Only the render queue encodes reads.
  private let textures: [any MTLTexture]
  private let opaqueCopy: any MTLRenderPipelineState
  private let state = Mutex(State())
  private let send: @Sendable (SurfaceCommand) -> Void

  /// `producer` is the peer of the control connection that carries this
  /// pool's commands. It must be the process the offer names.
  package static func connect(
    _ offer: EngineSurfacePool, session: UUID, producer: audit_token_t, device: any MTLDevice,
    send: @escaping @Sendable (SurfaceCommand) -> Void
  ) throws -> SurfaceFrames {
    let name = offer.id.service(session: session)
    // The sixth word is the process ID.
    guard pid_t(bitPattern: producer.val.5) == offer.producer,
      let handles = player_broker_receive(name, producer, PLAYER_BROKER_TIMEOUT_MS)
    else {
      throw FrameDisplayError.invalidLayout
    }
    return try SurfaceFrames(offer, handles: handles, device: device, send: send)
  }

  package init(
    _ offer: EngineSurfacePool, handles: CFArray, device: any MTLDevice,
    send: @escaping @Sendable (SurfaceCommand) -> Void
  ) throws {
    let surfaces = handles as NSArray
    guard surfaces.count == 3, (1...16384).contains(offer.width),
      (1...16384).contains(offer.height), offer.bytesPerRow >= offer.width * 4,
      offer.bytesPerRow <= Int(UInt32.max)
    else { throw FrameDisplayError.invalidLayout }
    id = offer.id
    layout = FrameLayout(
      generation: id.generation, width: offer.width, height: offer.height,
      bytesPerRow: offer.bytesPerRow, pixelFormat: .bgra)
    self.send = send
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: offer.width, height: offer.height, mipmapped: false)
    descriptor.storageMode = .shared
    opaqueCopy = try Self.opaqueCopy(on: device)
    var seen = Set<IOSurfaceID>()
    textures = try surfaces.map { handle in
      // An ID of 0 means there is no kernel surface behind the object.
      guard let surface = handle as? IOSurface, surface.surfaceID != 0,
        seen.insert(surface.surfaceID).inserted,
        surface.width == offer.width, surface.height == offer.height,
        surface.planeCount == 0, surface.bytesPerElement == 4,
        surface.pixelFormat == 0x4247_5241, surface.bytesPerRow == offer.bytesPerRow,
        surface.allocationSize >= offer.bytesPerRow * offer.height,
        let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
      else { throw FrameDisplayError.invalidLayout }
      return texture
    }
  }

  /// Whoever drops a pool without retiring it still owes the producer an answer.
  /// No command can be reading a slot here, because each one holds the pool.
  deinit { fail() }

  /// Copies a frame pixel for pixel and writes 1 as its alpha. A new layer blends
  /// over the previous picture until its first frame is on screen, so an alpha
  /// of 0 from the producer would make that frame invisible.
  private static func opaqueCopy(on device: any MTLDevice) throws -> any MTLRenderPipelineState {
    let library = try device.makeLibrary(
      source: """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 cover(uint id [[vertex_id]]) {
          return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
        }
        fragment float4 copy(float4 position [[position]],
                             texture2d<float, access::read> frame [[texture(0)]]) {
          return float4(frame.read(uint2(position.xy)).rgb, 1);
        }
        """, options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "cover")
    descriptor.fragmentFunction = library.makeFunction(name: "copy")
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    return try device.makeRenderPipelineState(descriptor: descriptor)
  }

  var hasFrame: Bool { state.withLock { $0.pending != nil } }

  /// A CPU reader must keep the lease even if a new publication displaces the
  /// pending frame or Metal finishes while the reader copies its pixels.
  final class Pin: Sendable {
    private let pool: SurfaceFrames
    private let frame: EngineSurfaceFrame

    fileprivate init(pool: SurfaceFrames, frame: EngineSurfaceFrame) {
      self.pool = pool
      self.frame = frame
    }

    func lend(_ body: (LentFrame) -> Void) -> Bool {
      withExtendedLifetime(self) { pool.lend(slot: frame.slot, body) }
    }

    deinit { pool.release(frame) }
  }

  func pinNewest() -> Pin? {
    state.withLock { state in
      guard !state.retired, !state.blanked, let frame = state.pending ?? state.drawn,
        state.readers[frame.slot] > 0, state.lastSequence[frame.slot] == frame.sequence
      else { return nil }
      state.readers[frame.slot] += 1
      return Pin(pool: self, frame: frame)
    }
  }

  private func release(_ frame: EngineSurfaceFrame) {
    let last = state.withLock { state in
      state.readers[frame.slot] -= 1
      return state.readers[frame.slot] == 0
    }
    if last { send(.release(frame)) }
  }

  /// The slot of the last frame handed to Metal. Until that command completes,
  /// the slot is lent to this pool and cannot change.
  var drawnSlot: Int? { state.withLock { $0.blanked ? nil : $0.drawn?.slot } }

  func surface(in slot: Int) -> IOSurfaceRef? {
    textures.indices.contains(slot) ? textures[slot].iosurface : nil
  }

  /// An unread lease can go straight back. A duplicate must never release
  /// a slot that a pending command still reads.
  @discardableResult
  package func publish(_ frame: EngineSurfaceFrame) -> Bool {
    guard frame.id == id, textures.indices.contains(frame.slot), frame.sequence > 0 else {
      return false
    }
    var skipped: EngineSurfaceFrame?
    var conflict = false
    let accepted = state.withLock { state in
      guard !state.retired, frame.sequence > state.lastSequence[frame.slot] else { return false }
      if state.readers[frame.slot] != 0 {
        conflict = true
        return false
      }
      state.lastSequence[frame.slot] = frame.sequence
      state.readers[frame.slot] = 1
      guard frame.sequence > state.newest else {
        skipped = frame
        return false
      }
      skipped = state.pending
      state.blanked = false
      state.newest = frame.sequence
      state.pending = frame
      return true
    }
    if let skipped { release(skipped) }
    if conflict { fail() }
    return accepted
  }

  @discardableResult
  func discardPending(retiring: Bool) -> Bool {
    let (changed, skipped) = state.withLock { state -> (Bool, EngineSurfaceFrame?) in
      guard !state.retired else { return (false, nil) }
      state.retired = retiring
      state.blanked = true
      defer { state.pending = nil }
      return (true, state.pending)
    }
    if let skipped { release(skipped) }
    return changed
  }

  func fail() {
    if discardPending(retiring: true) { send(.fallback(id)) }
  }

  func presented(_ sequence: UInt64) {
    state.withLock { $0.shown = max($0.shown, sequence) }
  }

  /// A missed frame may still be pending or already returned to the producer.
  var needsPresentation: Bool {
    state.withLock { !$0.retired && !$0.blanked && $0.newest > $0.shown }
  }

  /// Asks for a new publication, unless the newest frame is already on screen.
  func refresh() {
    if needsPresentation { send(.refresh(id)) }
  }

  /// Asks for the current picture again, on screen or not. Only for something a
  /// person asked for, such as a screenshot. See rule 16 of `SurfaceProtocol`.
  func requestPicture() {
    if state.withLock({ !$0.retired && !$0.blanked }) { send(.refresh(id)) }
  }

  func accepts(_ destination: any MTLTexture) -> Bool {
    destination.width == layout.width && destination.height == layout.height
      && destination.pixelFormat == .bgra8Unorm && destination.textureType == .type2D
      && destination.mipmapLevelCount == 1 && destination.sampleCount == 1
      // An empty set means the usage is unknown.
      && (destination.usage.isEmpty || destination.usage.contains(.renderTarget))
  }

  /// Returns the sequence it encoded, or nil if there is no frame to draw. A
  /// destination of the wrong kind leaves the frame pending. The caller commits
  /// this command immediately after encoding the copy.
  package func encode(to destination: any MTLTexture, commands: any MTLCommandBuffer) -> UInt64? {
    guard accepts(destination) else { return nil }
    guard
      let frame = state.withLock({ state -> EngineSurfaceFrame? in
        guard let frame = state.pending else { return nil }
        state.pending = nil
        state.drawn = frame
        return frame
      })
    else { return nil }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = destination
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
      complete(frame, success: false)
      return nil
    }
    encoder.setRenderPipelineState(opaqueCopy)
    encoder.setFragmentTexture(textures[frame.slot], index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    commands.addCompletedHandler { [self] buffer in
      complete(frame, success: buffer.status == .completed)
    }
    return frame.sequence
  }

  private func complete(_ frame: EngineSurfaceFrame, success: Bool) {
    if !success { fail() }
    release(frame)
  }
}
