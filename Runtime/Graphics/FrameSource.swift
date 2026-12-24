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
    var pending: EngineSurfaceFrame?
    var lastSequence: [UInt64] = [0, 0, 0]
    var reading = Set<Int>()
    var blanked = false
    var retired = false
  }

  let id: SurfaceGeneration
  let layout: FrameLayout
  // The texture array is immutable. Only the render queue encodes reads.
  private let textures: [any MTLTexture]
  private let state = Mutex(State())
  private let send: @Sendable (SurfaceCommand) -> Void

  static func service(session: UUID, pool: UUID) -> String {
    "org.local.emulatte.frames.1.\(geteuid()).\(session.uuidString).\(pool.uuidString)"
  }

  static func connect(
    _ offer: EngineSurfacePool, session: UUID, device: any MTLDevice,
    send: @escaping @Sendable (SurfaceCommand) -> Void
  ) throws -> SurfaceFrames {
    let name = service(session: session, pool: offer.id.pool)
    guard let handles = player_broker_receive(name, offer.producer) else {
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
    var seen = Set<IOSurfaceID>()
    textures = try surfaces.map { handle in
      guard let surface = handle as? IOSurface, seen.insert(surface.surfaceID).inserted,
        surface.width == offer.width, surface.height == offer.height,
        surface.planeCount == 0, surface.bytesPerElement == 4,
        surface.pixelFormat == 0x4247_5241, surface.bytesPerRow == offer.bytesPerRow,
        surface.allocationSize >= offer.bytesPerRow * offer.height,
        let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
      else { throw FrameDisplayError.invalidLayout }
      return texture
    }
  }

  var hasFrame: Bool { state.withLock { $0.pending != nil } }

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
      if state.reading.contains(frame.slot) || state.pending?.slot == frame.slot {
        conflict = true
        return false
      }
      state.lastSequence[frame.slot] = frame.sequence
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
    if let skipped { send(.release(skipped)) }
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
    if let skipped { send(.release(skipped)) }
    return changed
  }

  func fail() {
    if discardPending(retiring: true) { send(.fallback(id)) }
  }

  func refresh() {
    if state.withLock({ !$0.blanked && $0.newest > 0 }) { send(.refresh(id)) }
  }

  /// The caller commits this command immediately after encoding the blit.
  package func encode(to destination: any MTLTexture, commands: any MTLCommandBuffer) -> Bool {
    guard
      let frame = state.withLock({ state -> EngineSurfaceFrame? in
        guard let frame = state.pending else { return nil }
        state.pending = nil
        state.reading.insert(frame.slot)
        return frame
      })
    else { return false }
    guard destination.width == layout.width, destination.height == layout.height,
      destination.pixelFormat == .bgra8Unorm, let blit = commands.makeBlitCommandEncoder()
    else {
      complete(frame, success: false)
      return false
    }
    blit.copy(from: textures[frame.slot], to: destination)
    blit.endEncoding()
    commands.addCompletedHandler { [self] buffer in
      complete(frame, success: buffer.status == .completed)
    }
    return true
  }

  private func complete(_ frame: EngineSurfaceFrame, success: Bool) {
    _ = state.withLock { $0.reading.remove(frame.slot) }
    if !success { fail() }
    send(.release(frame))
  }
}
