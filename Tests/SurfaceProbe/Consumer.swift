import CoreGraphics
import EngineClient
import FileLocks
import FrameDisplay
import FrameMemory
import Metal
import QuartzCore
import Synchronization

private func verify(_ texture: any MTLTexture, sequence: UInt64, queue: any MTLCommandQueue) {
  let buffer = queue.device.makeBuffer(length: 256, options: .storageModeShared)!
  let commands = queue.makeCommandBuffer()!
  let blit = commands.makeBlitCommandEncoder()!
  blit.copy(
    from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
    sourceSize: MTLSize(width: 1, height: 1, depth: 1), to: buffer,
    destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 256)
  blit.endEncoding()
  commands.commit()
  commands.waitUntilCompleted()
  let pixel = buffer.contents().load(as: UInt32.self)
  precondition(pixel == (0xFF00_2FB5 | (UInt32(sequence) << 16)))
}

/// Where the consumer draws. Drawables cost what a window's would. A check needs
/// no display, so it uses textures of its own.
@MainActor
private func makeTargets(
  _ offer: EngineSurfacePool, device: any MTLDevice, isCheck: Bool
) -> (textures: [any MTLTexture], owners: [any CAMetalDrawable]) {
  if isCheck {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: offer.width, height: offer.height, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .private
    return ((0..<3).map { _ in device.makeTexture(descriptor: descriptor)! }, [])
  }
  let layer = CAMetalLayer()
  layer.device = device
  layer.framebufferOnly = false
  layer.pixelFormat = .bgra8Unorm
  layer.drawableSize = CGSize(width: offer.width, height: offer.height)
  let drawables = (0..<3).map { _ in layer.nextDrawable()! }
  return (drawables.map(\.texture), drawables)
}

@MainActor
func consume(session: UUID, window: UInt64, mode: Producer.Mode) async throws {
  let lock = LockFile.open("Displays/\(window).lock", O_CREAT | O_RDWR | O_EXLOCK, 0o600)
  precondition(lock >= 0)
  defer { close(lock) }
  let owner = Array("\(session.uuidString):\(getpid())".utf8)
  precondition(write(lock, owner, owner.count) == owner.count)
  let control = try EngineControl(socketPath: "control.sock")
  let events = try EngineEvents(socketPath: "control.sock")
  var reader = events.makeAsyncIterator()
  try await control.perform(.surface(.enable(window: window, session: session)))
  if mode == .window {
    return try await checkWindow(
      session: session, window: window, control: control, reader: &reader)
  }
  let isCheck = mode == .check
  guard case .surfacePool(let offer) = try await reader.next(), offer.id.window == window,
    let producer = control.peer
  else { fatalError("No offer") }

  let device = MTLCreateSystemDefaultDevice()!
  let queue = device.makeCommandQueue()!
  let start = Mutex<Double>(0)
  let frames = try SurfaceFrames.connect(
    offer, session: session, producer: producer, device: device
  ) { command in
    let done = CACurrentMediaTime()
    let elapsed = cpu() - start.withLock { $0 }
    control.post(.surface(command))
    if case .release = command, !isCheck { print("\(done) \(elapsed)") }
  }
  let targets = makeTargets(offer, device: device, isCheck: isCheck)
  func draw(_ frame: EngineSurfaceFrame) throws {
    try autoreleasepool {
      guard frames.publish(frame), let commands = queue.makeCommandBuffer() else {
        throw FrameDisplayError.invalidLayout
      }
      let texture = targets.textures[frame.slot]
      precondition(frames.encode(to: texture, commands: commands) == frame.sequence)
      commands.commit()
      commands.waitUntilCompleted()
      if frame.sequence <= 3 || isCheck { verify(texture, sequence: frame.sequence, queue: queue) }
    }
  }
  try await control.perform(.surface(.accept(offer.id)))
  while true {
    start.withLock { $0 = cpu() }
    guard case .surfaceFrame(let frame) = try await reader.next() else { break }
    try draw(frame)
  }
  guard isCheck else { return }

  try await control.perform(.surface(.refresh(offer.id)))
  guard case .surfaceFrame(let again) = try await reader.next() else {
    fatalError("No frame after a refresh")
  }
  try draw(again)
  try await control.perform(.surface(.fallback(offer.id)))
  guard case .layout(let ring) = try await reader.next(), ring.display == Int(window),
    case .frame(ring.display, 1) = try await reader.next()
  else { fatalError("No ring after a fallback") }
  // This checks every field of the shared memory header.
  try FrameDisplayView(frame: .zero).map(
    sharedMemoryName: ring.sharedMemoryName,
    layout: FrameLayout(
      generation: ring.generation, width: ring.width, height: ring.height,
      bytesPerRow: ring.bytesPerRow, pixelFormat: .bgra))
  for late in [SurfaceCommand.release(again), .refresh(offer.id), .fallback(offer.id)] {
    try await control.perform(.surface(late))
  }
}
