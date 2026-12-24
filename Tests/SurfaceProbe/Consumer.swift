import EngineClient
import FrameDisplay
import FrameMemory
import Metal
import QuartzCore
import Synchronization

private func inheritedPort() -> mach_port_t {
  var ports: mach_port_array_t?
  var count: mach_msg_type_number_t = 0
  precondition(mach_ports_lookup(mach_task_self_, &ports, &count) == KERN_SUCCESS)
  guard let ports, count > 0, ports[0] != 0 else { fatalError("No inherited broker port") }
  defer {
    vm_deallocate(
      mach_task_self_, vm_address_t(UInt(bitPattern: ports)),
      vm_size_t(Int(count) * MemoryLayout<mach_port_t>.stride))
  }
  return ports[0]
}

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

@MainActor
func consume(session: UUID, window: UInt64) async throws {
  let lock = open("Displays/\(window).lock", O_CREAT | O_RDWR | O_EXLOCK, 0o600)
  precondition(lock >= 0)
  defer { close(lock) }
  let owner = Array("\(session.uuidString):\(getpid())".utf8)
  precondition(write(lock, owner, owner.count) == owner.count)
  let port = inheritedPort()
  defer { mach_port_deallocate(mach_task_self_, port) }
  let control = try EngineControl(socketPath: "control.sock")
  let events = try EngineEvents(socketPath: "control.sock")
  var reader = events.makeAsyncIterator()
  try await control.perform(.surface(.enable(window: window, session: session)))
  guard case .surfacePool(let offer) = try await reader.next(),
    offer.id.window == window, let handles = player_broker_request(port, offer.producer)
  else { fatalError("Broker failed") }

  let device = MTLCreateSystemDefaultDevice()!
  let queue = device.makeCommandQueue()!
  let start = Mutex<Double>(0)
  let frames = try SurfaceFrames(offer, handles: handles, device: device) { command in
    let done = CACurrentMediaTime()
    let elapsed = cpu() - start.withLock { $0 }
    guard case .release = command else { fatalError("Surface failed") }
    control.post(.surface(command))
    print("\(done) \(elapsed)")
  }
  let layer = CAMetalLayer()
  layer.device = device
  layer.framebufferOnly = false
  layer.pixelFormat = .bgra8Unorm
  layer.drawableSize = CGSize(width: offer.width, height: offer.height)
  let targets = (0..<3).map { _ in layer.nextDrawable()! }
  try await control.perform(.surface(.accept(offer.id)))
  while true {
    start.withLock { $0 = cpu() }
    guard case .surfaceFrame(let frame) = try await reader.next() else { break }
    try autoreleasepool {
      guard frames.publish(frame), let commands = queue.makeCommandBuffer() else {
        throw FrameDisplayError.invalidLayout
      }
      let texture = targets[frame.slot].texture
      precondition(frames.encode(to: texture, commands: commands))
      commands.commit()
      commands.waitUntilCompleted()
      if frame.sequence <= 3 { verify(texture, sequence: frame.sequence, queue: queue) }
    }
  }
}
