import AppKit
import EngineClient
import IOSurface
import Metal
import Testing

@testable import FrameDisplay

@Suite("Private surface pool", .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct SurfaceFramesTests {
  private let device = MTLCreateSystemDefaultDevice()!

  private func pool(_ offer: EngineSurfacePool, _ log: SurfaceLog) throws -> SurfaceFrames {
    try SurfaceFrames(offer, handles: surfaceSlots() as CFArray, device: device, send: log.append)
  }

  /// A stand-in for a drawable whose pixels the CPU can read.
  private func target(
    _ change: (MTLTextureDescriptor) -> Void = { _ in }
  ) throws -> any MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .shared
    change(descriptor)
    return try #require(device.makeTexture(descriptor: descriptor))
  }

  @Test(arguments: [0, 13, 255] as [UInt8])
  func copiesEveryPixelAndMakesItOpaque(alpha: UInt8) throws {
    let slots = surfaceSlots()
    #expect(slots[2].lock(options: [], seed: nil) == KERN_SUCCESS)
    let bytes = slots[2].baseAddress.assumingMemoryBound(to: UInt8.self)
    var expected = [UInt8]()
    for y in 0..<64 {
      for x in 0..<64 {
        let pixel = [UInt8(4 * x), UInt8(4 * y), UInt8(x ^ y), alpha]
        for (index, value) in pixel.enumerated() { bytes[256 * y + 4 * x + index] = value }
        expected += pixel.dropLast() + [255]
      }
    }
    #expect(slots[2].unlock(options: [], seed: nil) == KERN_SUCCESS)

    let frames = try SurfaceFrames(
      surfaceOffer(), handles: slots as CFArray, device: device) { _ in }
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 2)))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    let destination = try target()
    #expect(frames.encode(to: destination, commands: commands) == 1)
    commands.commit()
    commands.waitUntilCompleted()
    #expect(commands.status == .completed)
    var copied = [UInt8](repeating: 0, count: expected.count)
    destination.getBytes(
      &copied, bytesPerRow: 256, from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
    #expect(copied == expected)
  }

  @Test func requiresThreeDistinctMatchingHandles() throws {
    let slots = surfaceSlots()
    for handles in [Array(slots.prefix(2)), [slots[0], slots[0], slots[2]]] {
      #expect(throws: FrameDisplayError.invalidLayout) {
        try SurfaceFrames(surfaceOffer(), handles: handles as CFArray, device: device) { _ in }
      }
    }
    let wrongStride = EngineSurfacePool(
      id: surfaceOffer().id, producer: getpid(), width: 64, height: 64, bytesPerRow: 512)
    #expect(throws: FrameDisplayError.invalidLayout) {
      try SurfaceFrames(wrongStride, handles: slots as CFArray, device: device) { _ in }
    }
  }

  @Test func rejectsSurfacesThatDoNotMatchTheOffer() throws {
    func surface(_ change: [IOSurfacePropertyKey: any Sendable]) throws -> IOSurface {
      let properties: [IOSurfacePropertyKey: any Sendable] = [
        .width: 64, .height: 64, .bytesPerElement: 4, .bytesPerRow: 256,
        .pixelFormat: 0x4247_5241,
      ]
      let made = IOSurface(properties: properties.merging(change) { $1 })
      return try #require(made)
    }
    let plane: [IOSurfacePropertyKey: any Sendable] = [
      .planeWidth: 64, .planeHeight: 64, .planeBytesPerElement: 4, .planeBytesPerRow: 256,
      .planeOffset: 0, .planeSize: 256 * 64,
    ]
    let wrong = [
      ("narrow", try surface([.width: 32])),
      ("wide", try surface([.width: 65, .bytesPerRow: 320])),
      ("short", try surface([.height: 32])),
      ("tall", try surface([.height: 65])),
      ("RGBA", try surface([.pixelFormat: 0x5247_4241])),
      ("half the bytes per pixel", try surface([.bytesPerElement: 2])),
      ("long rows", try surface([.bytesPerRow: 512])),
      ("planar", try surface([.planeInfo: [plane], .allocSize: 65536])),
    ]
    for (name, odd) in wrong {
      for position in 0..<3 {
        var slots = surfaceSlots()
        slots[position] = odd
        #expect(throws: FrameDisplayError.invalidLayout, "\(name) in slot \(position)") {
          try SurfaceFrames(surfaceOffer(), handles: slots as CFArray, device: device) { _ in }
        }
      }
    }
    let notSurfaces = [1, 2, 3] as NSArray as CFArray
    #expect(throws: FrameDisplayError.invalidLayout) {
      try SurfaceFrames(surfaceOffer(), handles: notSurfaces, device: device) { _ in }
    }
  }

  @Test func returnedOnlyAfterGPUCompletionEvenAcrossRetirement() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let frame = EngineSurfaceFrame(id: frames.id, sequence: 10, slot: 1)
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    let destination = try target()
    #expect(frames.publish(frame))
    #expect(frames.encode(to: destination, commands: commands) == 10)
    #expect(!frames.publish(frame))
    frames.discardPending(retiring: true)
    #expect(log.commands.isEmpty)
    commands.commit()
    commands.waitUntilCompleted()
    #expect(commands.status == .completed)
    #expect(log.commands == [.release(frame)])
    #expect(!frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 11, slot: 0)))
  }

  @Test func replacingAPendingFrameWaitsForEveryStillReader() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let first = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 1)
    let second = EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 2)
    #expect(frames.publish(first))
    do {
      let firstPin = try #require(frames.pinNewest())
      let read = FrameSource.surfaces(frames).lendNewest { _ in
        #expect(frames.publish(second))
        #expect(log.commands.isEmpty)
      }
      #expect(read)
      #expect(firstPin.lend { _ in })
      #expect(log.commands.isEmpty)
      withExtendedLifetime(firstPin) {}
    }
    #expect(log.commands == [.release(first)])
    #expect(frames.hasFrame)
    frames.discardPending(retiring: true)
    #expect(log.commands == [.release(first), .release(second)])
  }

  @Test func theGPUCanFinishBeforeTheStillIsRead() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let frame = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 2)
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    #expect(frames.publish(frame))
    #expect(frames.encode(to: try target(), commands: commands) == 1)
    do {
      let pin = try #require(frames.pinNewest())
      commands.commit()
      commands.waitUntilCompleted()
      #expect(log.commands.isEmpty)
      let read = pin.lend { _ in
        frames.discardPending(retiring: true)
        #expect(log.commands.isEmpty)
        #expect(frames.pinNewest() == nil)
      }
      #expect(read)
    }
    #expect(log.commands == [.release(frame)])
  }

  @Test func coalescesUnreadAndRejectsOlderOrDuplicateLeases() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let first = EngineSurfaceFrame(id: frames.id, sequence: 10, slot: 0)
    let newest = EngineSurfaceFrame(id: frames.id, sequence: 12, slot: 2)
    let late = EngineSurfaceFrame(id: frames.id, sequence: 11, slot: 1)
    #expect(frames.publish(first))
    #expect(frames.publish(newest))
    #expect(!frames.publish(late))
    #expect(!frames.publish(first))
    #expect(!frames.publish(newest))
    #expect(log.commands == [.release(first), .release(late)])
    frames.discardPending(retiring: false)
    frames.refresh()
    #expect(!frames.hasFrame)
    #expect(log.commands.last == .release(newest))
    #expect(!frames.publish(newest))
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 13, slot: 0)))
  }

  @Test func reusingASlotTheGPUStillReadsRetiresThePool() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let reading = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 1)
    let waiting = EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 0)
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    #expect(frames.publish(reading))
    #expect(frames.encode(to: try target(), commands: commands) == 1)
    #expect(frames.publish(waiting))
    #expect(!frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 3, slot: 1)))
    // The slot being read goes back only when the GPU is done with it.
    #expect(log.commands == [.release(waiting), .fallback(frames.id)])
    commands.commit()
    commands.waitUntilCompleted()
    #expect(log.commands == [.release(waiting), .fallback(frames.id), .release(reading)])
  }

  @Test func droppingAPoolReturnsItsLeaseAndRetiresIt() throws {
    let log = SurfaceLog()
    var frames: SurfaceFrames? = try pool(surfaceOffer(), log)
    let id = try #require(frames?.id)
    let frame = EngineSurfaceFrame(id: id, sequence: 1, slot: 0)
    #expect(frames?.publish(frame) == true)
    frames = nil
    #expect(log.commands == [.release(frame), .fallback(id)])
  }

  @Test func refreshesOnlyWhenTheNewestFrameIsNotOnScreen() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    frames.refresh()
    #expect(log.commands.isEmpty)
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 4, slot: 0)))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    #expect(frames.encode(to: try target(), commands: commands) == 4)
    commands.commit()
    commands.waitUntilCompleted()
    frames.presented(3)
    frames.refresh()
    #expect(log.commands.filter { $0 == .refresh(frames.id) }.count == 1)
    frames.presented(4)
    frames.refresh()
    #expect(log.commands.filter { $0 == .refresh(frames.id) }.count == 1)
  }

  @Test func aDestinationOfTheWrongKindLeavesTheFramePending() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 0)))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    let wrong = [
      try target { $0.width = 32 },
      try target { $0.height = 32 },
      try target { $0.pixelFormat = .rgba8Unorm },
      try target { $0.mipmapLevelCount = 2 },
      try target { $0.textureType = .type2DArray },
      try target { $0.usage = .shaderRead },
    ]
    for destination in wrong {
      #expect(!frames.accepts(destination))
      #expect(frames.encode(to: destination, commands: commands) == nil)
    }
    #expect(frames.hasFrame)
    #expect(log.commands.isEmpty)
    #expect(frames.encode(to: try target(), commands: commands) == 1)
  }

  @Test func reusingAnOutstandingSlotRetiresThePool() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let first = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 1)
    #expect(frames.publish(first))
    #expect(!frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 1)))
    #expect(!frames.hasFrame)
    #expect(log.commands == [.release(first), .fallback(frames.id)])
  }

  @MainActor @Test func hiddenViewReplacesPoolsAndIgnoresOldCallbacks() throws {
    let view = FrameDisplayView(frame: .zero)
    let log = SurfaceLog()
    let first = try pool(surfaceOffer(), log)
    let resized = try pool(surfaceOffer(generation: 2), log)
    let rebooted = try pool(surfaceOffer(), log)
    let old = EngineSurfaceFrame(id: first.id, sequence: 99, slot: 1)
    var installed = 0
    view.onLayoutInstalled = { installed += 1 }
    view.install(first)
    view.signalNewFrame(old)
    #expect(first.hasFrame)
    view.install(resized)
    #expect(installed == 2)
    #expect(log.commands == [.release(old)])
    view.install(rebooted)
    view.fallback(from: resized.id)
    view.signalNewFrame(old)
    #expect(view.presenter?.source.pool === rebooted)
    #expect(!rebooted.hasFrame)
    let current = EngineSurfaceFrame(id: rebooted.id, sequence: 1, slot: 0)
    view.signalNewFrame(current)
    #expect(rebooted.hasFrame)
    view.blank()
    #expect(!rebooted.hasFrame)
    #expect(log.commands.last == .release(current))
    view.releaseLayout()
    #expect(view.presenter == nil)
  }

  /// Rule 22. The layout line may have been on its way before the accept, so the
  /// producer has to hear that the view left the pool.
  @MainActor @Test func aRingLayoutOverAPoolTellsTheProducer() throws {
    let view = FrameDisplayView(frame: .zero)
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let waiting = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 0)
    view.install(frames)
    view.signalNewFrame(waiting)
    try withFrameMemory(frames.layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: frames.layout)
    }
    guard case .ring = view.presenter?.source else {
      Issue.record("The ring should have replaced the pool")
      return
    }
    // The frame that waited goes back first, then the pool itself.
    #expect(log.commands == [.release(waiting), .fallback(frames.id)])
    // Whatever the pool is still sent is not this view's any more.
    view.signalNewFrame(EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 1))
    #expect(log.commands.count == 2)
  }

  /// A newer pool retires the older one by its accept alone, and a ring layout
  /// with no pool under it has nobody to tell.
  @MainActor @Test func onlyLeavingAPoolForARingIsAFallback() throws {
    let view = FrameDisplayView(frame: .zero)
    let log = SurfaceLog()
    let first = try pool(surfaceOffer(), log)
    let second = try pool(surfaceOffer(generation: 2), log)
    try withFrameMemory(first.layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: first.layout)
    }
    view.install(first)
    view.install(second)
    #expect(log.commands.isEmpty)
  }

  /// Rule 21. A new stream repeats the event of every lent slot.
  @Test func aRepeatedLeaseIsIgnoredWhileItWaitsAndWhileItIsRead() throws {
    let log = SurfaceLog()
    let frames = try pool(surfaceOffer(), log)
    let read = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 1)
    let waiting = EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 0)
    #expect(frames.publish(read))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    #expect(frames.encode(to: try target(), commands: commands) == 1)
    #expect(frames.publish(waiting))

    // Metal still reads the first and the second waits. Both are the same leases again.
    #expect(!frames.publish(read))
    #expect(!frames.publish(waiting))
    #expect(frames.hasFrame)
    #expect(log.commands.isEmpty)

    commands.commit()
    commands.waitUntilCompleted()
    #expect(log.commands == [.release(read)])
  }

  @MainActor @Test func fallbackKeepsTheMappedRing() throws {
    let view = FrameDisplayView(frame: .zero)
    let frames = try pool(surfaceOffer(), SurfaceLog())
    try withFrameMemory(frames.layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: frames.layout)
      guard case .ring(let original) = view.presenter?.source else {
        Issue.record("The ring should be the default")
        return
      }
      view.install(frames)
      #expect(view.presenter?.source.pool === frames)
      view.fallback(from: frames.id)
      guard case .ring(let restored) = view.presenter?.source else {
        Issue.record("Missing ring after fallback")
        return
      }
      #expect(original === restored)
    }
  }
}
