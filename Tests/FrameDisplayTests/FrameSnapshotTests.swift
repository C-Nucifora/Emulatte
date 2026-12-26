import AppKit
import EngineClient
import IOSurface
import Metal
import Testing
import TestSupport

@testable import FrameDisplay

@Suite("Still pictures of the newest frame")
struct FrameSnapshotTests {
  private let layout = FrameLayout(
    generation: 7, width: 2, height: 2, bytesPerRow: 8, pixelFormat: .rgba)
  /// Red, green, blue and a fourth byte that must not show.
  private let frame: [UInt8] = [1, 2, 3, 0, 4, 5, 6, 32, 7, 8, 9, 128, 10, 11, 12, 255]

  /// Publishes `frame` as the ring's first frame, which lives in its second buffer.
  private func publish(at base: UnsafeMutableRawPointer) {
    UnsafeMutableRawBufferPointer(start: base + 2 * 16_384, count: frame.count)
      .copyBytes(from: frame)
    base.storeBytes(of: UInt64(1).littleEndian, toByteOffset: 48, as: UInt64.self)
  }

  /// The image's rows without their padding.
  private func pixels(of image: CGImage) throws -> [UInt8] {
    let data = try #require(image.dataProvider?.data) as Data
    return (0..<image.height).flatMap { row in
      let start = row * image.bytesPerRow
      return [UInt8](data[start..<start + image.width * 4])
    }
  }

  @Test func aRingGivesItsNewestFrameAsOpaqueBGRA() throws {
    try withFrameMemory(layout) { name, base in
      let ring = try SharedFrameRing(name: name, layout: layout)
      // Nothing is published yet.
      #expect(FrameSource.ring(ring).snapshot() == nil)
      publish(at: base)
      let image = try #require(FrameSource.ring(ring).snapshot())
      #expect(image.width == 2)
      #expect(image.height == 2)
      #expect(image.alphaInfo == .noneSkipFirst)
      #expect(try pixels(of: image) == [3, 2, 1, 255, 6, 5, 4, 255, 9, 8, 7, 255, 12, 11, 10, 255])
    }
  }

  @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "This Mac has no Metal device"))
  func aPoolLendsAPendingOrDrawingFrameUntilItGoesBack() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let slots = surfaceSlots()
    #expect(slots[1].lock(options: [], seed: nil) == KERN_SUCCESS)
    let bytes = slots[1].baseAddress.assumingMemoryBound(to: UInt8.self)
    var expected = [UInt8]()
    for y in 0..<64 {
      for x in 0..<64 {
        let pixel = [UInt8(4 * x), UInt8(4 * y), UInt8(x ^ y), 7]
        for (index, value) in pixel.enumerated() { bytes[256 * y + 4 * x + index] = value }
        expected += pixel
      }
    }
    #expect(slots[1].unlock(options: [], seed: nil) == KERN_SUCCESS)

    let log = SurfaceLog()
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: slots as CFArray, device: device, send: log.append)
    // No frame has arrived.
    #expect(FrameSource.surfaces(frames).snapshot() == nil)
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 1)))
    let waiting = try #require(FrameSource.surfaces(frames).snapshot())
    #expect(waiting.alphaInfo == .noneSkipFirst)
    #expect(try pixels(of: waiting) == expected)
    // A snapshot neither draws the frame nor gives its slot back.
    #expect(frames.hasFrame)
    #expect(log.commands.isEmpty)

    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .shared
    let destination = try #require(device.makeTexture(descriptor: descriptor))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    #expect(frames.encode(to: destination, commands: commands) == 1)
    #expect(!frames.hasFrame)
    let drawn = try #require(FrameSource.surfaces(frames).snapshot())
    #expect(try pixels(of: drawn) == expected)
    commands.commit()
    commands.waitUntilCompleted()
    #expect(FrameSource.surfaces(frames).snapshot() == nil)

    frames.fail()
    #expect(FrameSource.surfaces(frames).snapshot() == nil)
  }

  /// What a screenshot and the first picture of a recording read.
  @MainActor @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "This Mac has no Metal device"))
  func aViewLendsItsNewestFrameOffTheMainThread() async throws {
    struct Copy: Equatable, Sendable {
      var pixels: [UInt8]
      var width: Int
      var height: Int
      var onMainThread: Bool
    }
    let view = FrameDisplayView(frame: .zero)
    func lent() async throws -> Copy? {
      try await bounded { @MainActor in
        await withCheckedContinuation { continuation in
          view.lendNewestFrame { frame in
            continuation.resume(
              returning: frame.map {
                Copy(
                  pixels: [UInt8](
                    UnsafeRawBufferPointer(start: $0.pixels, count: $0.bytesPerRow * $0.height)),
                  width: $0.width, height: $0.height, onMainThread: Thread.isMainThread)
              })
          }
        }
      }
    }
    // No layout is mapped, and then nothing is published.
    #expect(try await lent() == nil)
    try withFrameMemory(layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: layout)
    }
    #expect(try await lent() == nil)

    // The view keeps its own mapping after the test's side is gone.
    try withFrameMemory(layout) { name, base in
      try view.map(sharedMemoryName: name, layout: layout)
      publish(at: base)
    }
    let copy = try #require(try await lent())
    #expect(copy.pixels == [3, 2, 1, 255, 6, 5, 4, 255, 9, 8, 7, 255, 12, 11, 10, 255])
    #expect(copy.width == 2 && copy.height == 2)
    #expect(!copy.onMainThread)
  }

  @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "This Mac has no Metal device"))
  func aPoolLendsASlotInPlace() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: device) { _ in }
    // There is no fourth slot.
    var sizes: [[Int]] = []
    let missing = frames.lend(slot: 3) { sizes.append([$0.width]) }
    #expect(!missing)
    let found = frames.lend(slot: 2) { sizes.append([$0.width, $0.height, $0.bytesPerRow]) }
    #expect(found)
    #expect(sizes == [[64, 64, 256]])
  }

  @MainActor @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "This Mac has no Metal device"))
  func aViewHasNoPictureUntilAFrameIsPublished() throws {
    let view = FrameDisplayView(frame: .zero)
    #expect(view.snapshot() == nil)
    try withFrameMemory(layout) { name, base in
      try view.map(sharedMemoryName: name, layout: layout)
      #expect(view.snapshot() == nil)
      publish(at: base)
      let image = try #require(view.snapshot())
      // One point per pixel of the display.
      #expect(image.size == NSSize(width: 2, height: 2))
    }
  }
}
