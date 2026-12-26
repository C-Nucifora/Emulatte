import CoreGraphics
import EngineClient
import Foundation
import IOSurface
import Metal
import QuartzCore
import Synchronization
import Testing

@testable import FrameDisplay

/// Commands a pool or view sent, in order.
final class SurfaceLog: Sendable {
  private let storage = Mutex<[SurfaceCommand]>([])
  var commands: [SurfaceCommand] { storage.withLock { $0 } }
  func append(_ command: SurfaceCommand) { storage.withLock { $0.append(command) } }
}

func surfaceOffer(generation: UInt32 = 1) -> EngineSurfacePool {
  EngineSurfacePool(
    id: SurfaceGeneration(window: 3, generation: generation, pool: UUID()),
    producer: getpid(), width: 64, height: 64, bytesPerRow: 256)
}

func surfaceSlots(width: Int = 64, height: Int = 64) -> [IOSurface] {
  (0..<3).map { _ in
    IOSurface(properties: [
      .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: width * 4,
      .pixelFormat: 0x4247_5241,
    ])!
  }
}

/// A layer in no window. It vends drawables that never reach a screen.
struct DetachedLayer: @unchecked Sendable {
  private let layer = CAMetalLayer()

  init(_ device: any MTLDevice, size: Int) {
    layer.device = device
    layer.framebufferOnly = false
    layer.pixelFormat = .bgra8Unorm
    layer.drawableSize = CGSize(width: size, height: size)
  }

  func next() -> (any CAMetalDrawable)? { layer.nextDrawable() }

  func requireDrawables() throws {
    guard autoreleasepool(invoking: { next() != nil }) else {
      try Test.cancel("A layer without a window has no drawables in this session")
    }
  }
}

private let hasMetal = MTLCreateSystemDefaultDevice() != nil

@MainActor
@Suite("Surface presenter", .enabled(if: hasMetal, "This Mac has no Metal device"))
struct SurfacePresenterTests {
  private let queue = MTLCreateSystemDefaultDevice()!.makeCommandQueue()!
  private let log = SurfaceLog()

  private func pool() throws -> SurfaceFrames {
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: queue.device, send: log.append)
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 0)))
    return frames
  }

  @Test func aMissingDrawableKeepsTheFrameForARetry() throws {
    let frames = try pool()
    let outcomes = Mutex<[Bool]>([])
    let presenter = FramePresenter(
      source: .surfaces(frames), commandQueue: queue, drawables: { nil })
    presenter.setVisible(true)
    for _ in 0..<20 {
      presenter.render(force: true, onPresented: { value in outcomes.withLock { $0.append(value) } })
    }
    #expect(outcomes.withLock { $0 } == Array(repeating: false, count: 20))
    #expect(frames.hasFrame)
    #expect(log.commands.isEmpty)
  }

  @Test func onlyASustainedSizeMismatchRetiresThePool() throws {
    let frames = try pool()
    let wrong = DetachedLayer(queue.device, size: 32)
    let right = DetachedLayer(queue.device, size: 64)
    try wrong.requireDrawables()
    try right.requireDrawables()
    let source = Mutex(false)
    let presenter = FramePresenter(
      source: .surfaces(frames), commandQueue: queue,
      drawables: { source.withLock { $0 } ? right.next() : wrong.next() })
    presenter.setVisible(true)
    let outcomes = Mutex<[Bool]>([])
    let report: @Sendable (Bool) -> Void = { value in outcomes.withLock { $0.append(value) } }

    // The layer reuses a drawable only once the last reference to it is gone.
    func render(_ count: Int = 1, onPresented: (@Sendable (Bool) -> Void)? = nil) {
      for _ in 0..<count {
        autoreleasepool { presenter.render(force: true, onPresented: onPresented) }
      }
    }
    render(FramePresenter.mismatchLimit - 1, onPresented: report)
    #expect(outcomes.withLock { $0 } == [false, false, false, false, false])
    #expect(frames.hasFrame)
    #expect(log.commands.isEmpty)

    // The right size draws the frame that was waiting and starts the count again.
    source.withLock { $0 = true }
    render()
    #expect(!frames.hasFrame)
    source.withLock { $0 = false }
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 1)))
    render(FramePresenter.mismatchLimit - 1)
    #expect(frames.hasFrame)
    #expect(!log.commands.contains(.fallback(frames.id)))
    render()
    #expect(!frames.hasFrame)
    #expect(log.commands.contains(.fallback(frames.id)))
  }

  @Test func reportsWhenThereIsNothingLeftToEncode() throws {
    let frames = try pool()
    let layer = DetachedLayer(queue.device, size: 64)
    try layer.requireDrawables()
    let presenter = FramePresenter(
      source: .surfaces(frames), commandQueue: queue,
      drawables: {
        // The frame goes away while the compositor keeps the caller waiting.
        frames.discardPending(retiring: false)
        return layer.next()
      })
    presenter.setVisible(true)
    let outcomes = Mutex<[Bool]>([])
    presenter.render(force: true, onPresented: { value in outcomes.withLock { $0.append(value) } })
    #expect(outcomes.withLock { $0 } == [false])
    #expect(!log.commands.contains(.fallback(frames.id)))
  }

  @Test func aDisplayThatNeverReportsTimesStillCountsAsShowingThePicture() throws {
    let presenter = FramePresenter(source: .surfaces(try pool()), commandQueue: queue)
    let early = (1..<FramePresenter.unreportedLimit).map { _ in presenter.countUnreported(0) }
    #expect(early.allSatisfy { !$0 })
    #expect(presenter.countUnreported(0))
    // One real time shows that the display does report, so misses count afresh.
    #expect(!presenter.countUnreported(5))
    #expect(!presenter.countUnreported(0))
  }

  /// Rule 16. A frame that arrives is drawn, never answered with a refresh. Only a
  /// forced draw with nothing to draw asks, as when a window is uncovered.
  @Test func aNewFrameIsNeverAnsweredWithARefresh() throws {
    let frames = try pool()
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    let target = try #require(queue.device.makeTexture(descriptor: descriptor))
    let commands = try #require(queue.makeCommandBuffer())
    #expect(frames.encode(to: target, commands: commands) == 1)
    commands.commit()
    commands.waitUntilCompleted()
    // The frame was drawn off screen, so the pool has not heard that it was shown.
    let presenter = FramePresenter(
      source: .surfaces(frames), commandQueue: queue, drawables: { nil })
    presenter.setVisible(true)
    func refreshes() -> Int { log.commands.filter { $0 == .refresh(frames.id) }.count }

    // What `signalNewFrame` does after a frame arrives: an unforced draw.
    presenter.render(force: false)
    #expect(refreshes() == 0)
    // Taking the frame as shown tells the pool and asks nothing.
    for _ in 1..<FramePresenter.unreportedLimit { _ = presenter.settle(0, sequence: 1) }
    #expect(refreshes() == 0)

    presenter.render(force: true)
    #expect(refreshes() == 1)
    // Hidden, even a forced draw asks nothing.
    presenter.setVisible(false)
    presenter.render(force: true)
    #expect(refreshes() == 1)
  }

  @Test func hidingDuringEncodingReturnsTheSlotWithoutPresenting() throws {
    let frames = try pool()
    let frame = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 0)
    let layer = DetachedLayer(queue.device, size: 64)
    try layer.requireDrawables()
    let presenter = FramePresenter(
      source: .surfaces(frames), commandQueue: queue, drawables: { layer.next() })
    presenter.setVisible(true)
    let outcomes = Mutex<[Bool]>([])
    autoreleasepool {
      presenter.render(
        force: false, onPresented: { value in outcomes.withLock { $0.append(value) } },
        reportTime: { _ in Issue.record("A hidden frame reported a presentation time") },
        tap: { _ in presenter.setVisible(false) })
    }
    #expect(outcomes.withLock { $0 } == [false])
    let fence = try #require(queue.makeCommandBuffer())
    fence.commit()
    fence.waitUntilCompleted()
    #expect(log.commands == [.release(frame)])
    presenter.setVisible(true)
    presenter.render(force: true)
    #expect(log.commands == [.release(frame), .refresh(frames.id)])
  }

  /// A recording reads each frame here, while its slot is still lent to the pool.
  @Test func aDrawnSurfaceFrameIsLentToTheTap() throws {
    let frames = try pool()
    let layer = DetachedLayer(queue.device, size: 64)
    try layer.requireDrawables()
    let presenter = FramePresenter(
      source: .surfaces(frames), commandQueue: queue, drawables: { layer.next() })
    presenter.setVisible(true)
    let taps = Mutex<[[Int]]>([])
    let log = log
    let tap: @Sendable (LentFrame) -> Void = { frame in
      // Nothing was released yet, so the producer cannot have the slot back.
      let lent = log.commands.isEmpty ? 1 : 0
      taps.withLock { $0.append([frame.width, frame.height, frame.bytesPerRow, lent]) }
    }
    autoreleasepool { presenter.render(force: true, tap: tap) }
    #expect(taps.withLock { $0 } == [[64, 64, 256, 1]])
    #expect(!frames.hasFrame)
    // Nothing new arrived, so a second draw has nothing to lend.
    autoreleasepool { presenter.render(force: true, tap: tap) }
    #expect(taps.withLock { $0 }.count == 1)
  }

  @Test func aDrawnRingFrameIsLentToTheTap() throws {
    let layout = FrameLayout(
      generation: 3, width: 64, height: 64, bytesPerRow: 256, pixelFormat: .bgra)
    let layer = DetachedLayer(queue.device, size: 64)
    try layer.requireDrawables()
    try withFrameMemory(layout) { name, base in
      let ring = try SharedFrameRing(name: name, layout: layout)
      let presenter = FramePresenter(
        source: .ring(ring), commandQueue: queue, drawables: { layer.next() })
      presenter.setVisible(true)
      let taps = Mutex<[[UInt8]]>([])
      let tap: @Sendable (LentFrame) -> Void = { frame in
        let first = UnsafeRawBufferPointer(start: frame.pixels, count: 4)
        taps.withLock { $0.append([UInt8](first)) }
      }
      // Nothing is published, so nothing is drawn or lent.
      autoreleasepool { presenter.render(force: true, tap: tap) }
      #expect(taps.withLock { $0 }.isEmpty)

      // Frame 1 lives in the second buffer. Its fourth byte comes out opaque.
      let pixel: [UInt8] = [10, 20, 30, 0]
      UnsafeMutableRawBufferPointer(start: base + 2 * 16_384, count: 4).copyBytes(from: pixel)
      base.storeBytes(of: UInt64(1).littleEndian, toByteOffset: 48, as: UInt64.self)
      autoreleasepool { presenter.render(force: true, tap: tap) }
      #expect(taps.withLock { $0 } == [[10, 20, 30, 255]])
      // A still window draws the same frame again when asked, and lends it again.
      autoreleasepool { presenter.render(force: true, tap: tap) }
      #expect(taps.withLock { $0 }.count == 2)
    }
  }

  /// What the drawable's handler calls. A time that arrives must reach the count.
  @Test func aRealTimeBetweenMissesStartsTheCountAfresh() throws {
    let presenter = FramePresenter(source: .surfaces(try pool()), commandQueue: queue)
    func misses(_ count: Int) -> [Bool] {
      (0..<count).map { _ in presenter.settle(0, sequence: nil) }
    }
    #expect(misses(FramePresenter.unreportedLimit - 1).allSatisfy { !$0 })
    #expect(presenter.settle(5, sequence: nil))
    #expect(misses(FramePresenter.unreportedLimit - 1).allSatisfy { !$0 })
    #expect(presenter.settle(0, sequence: nil))
  }

  @Test func aPoolHearsOfAFrameThatCountsAsShownWithoutATime() throws {
    let frames = try pool()
    let presenter = FramePresenter(source: .surfaces(frames), commandQueue: queue)
    func refreshes() -> Int {
      frames.refresh()
      return log.commands.filter { $0 == .refresh(frames.id) }.count
    }
    for _ in 1..<FramePresenter.unreportedLimit {
      #expect(!presenter.settle(0, sequence: 1))
    }
    // Nobody can say yet that the frame was shown, so the pool asks for it again.
    #expect(refreshes() == 1)
    #expect(presenter.settle(0, sequence: 1))
    #expect(refreshes() == 1)
  }

  @Test func aPoolHearsOfAFrameShownAtARealTime() throws {
    let frames = try pool()
    let presenter = FramePresenter(source: .surfaces(frames), commandQueue: queue)
    #expect(presenter.settle(5, sequence: 1))
    frames.refresh()
    #expect(log.commands.isEmpty)
  }
}
