import AppKit
import EngineClient
import Foundation
import IOSurface
import Metal
import Synchronization
import Testing
import TestSupport

@testable import FrameDisplay

@MainActor
private final class Shown {
  var names = [String]()
}

private final class Weak {
  weak var ring: SharedFrameRing?
  init(_ ring: SharedFrameRing?) { self.ring = ring }
}

@MainActor
@Suite(
  "Surface offers in a view", .timeLimit(.minutes(1)),
  .enabled(if: MTLCreateSystemDefaultDevice() != nil, "This Mac has no Metal device"))
struct SurfaceViewTests {
  private let view = FrameDisplayView(frame: .zero)
  private let log = SurfaceLog()

  private func connect(
    _ offer: EngineSurfacePool, onFirstFrame: (@MainActor @Sendable () -> Void)? = nil,
    using importer: FrameDisplayView.SurfaceImport? = nil,
    answer: @escaping @Sendable (SurfaceCommand) -> Result<Void, EngineError> = { _ in
      .success(())
    }
  ) {
    let log = log
    view.connect(
      offer, onFirstFrame: onFirstFrame,
      post: { command, completion in
        log.append(command)
        completion?(answer(command))
      },
      using: importer ?? { device, send in
        try SurfaceFrames(offer, handles: surfaceSlots() as CFArray, device: device, send: send)
      })
  }

  private func eventually(
    _ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition(), sourceLocation: sourceLocation)
  }

  private var ring: SharedFrameRing? {
    if case .ring(let ring) = view.presenter?.source { return ring }
    return nil
  }

  @Test func aFailedSecondOfferLeavesTheActivePoolAlone() async throws {
    let first = surfaceOffer()
    let second = surfaceOffer(generation: 2)
    let layout = FrameLayout(
      generation: 1, width: 64, height: 64, bytesPerRow: 256, pixelFormat: .bgra)
    let shown = Shown()
    try withFrameMemory(layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: layout)
    }
    let original = try #require(ring)
    view.onFirstFrame = { shown.names.append("ring") }

    connect(first, onFirstFrame: { shown.names.append("first") })
    // Until the surfaces arrive, the ring keeps drawing.
    #expect(ring === original)
    try await eventually { log.commands == [.accept(first.id)] }
    let pool = try #require(view.presenter?.source.pool)

    connect(
      second, onFirstFrame: { shown.names.append("second") },
      using: { _, _ in throw FrameDisplayError.invalidLayout })
    try await eventually { log.commands.contains(.fallback(second.id)) }
    #expect(view.presenter?.source.pool === pool)
    #expect(!log.commands.contains(.fallback(first.id)))
    view.signalNewFrame(EngineSurfaceFrame(id: first.id, sequence: 1, slot: 0))
    #expect(pool.hasFrame)
    view.onFirstFrame?()
    #expect(shown.names == ["first"])

    // The ring matches the first pool, so that is the one that brings it back.
    pool.fail()
    try await eventually { ring != nil }
    #expect(ring === original)
    view.onFirstFrame?()
    #expect(shown.names == ["first", "ring"])
  }

  @Test func aLaterPoolNeverRestoresTheRingOfAnOlderGeneration() async throws {
    let first = surfaceOffer()
    let second = surfaceOffer(generation: 2)
    let layout = FrameLayout(
      generation: 1, width: 64, height: 64, bytesPerRow: 256, pixelFormat: .bgra)
    try withFrameMemory(layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: layout)
    }
    connect(first)
    try await eventually { log.commands.contains(.accept(first.id)) }
    connect(second, onFirstFrame: { Issue.record("The second pool never drew") })
    try await eventually { log.commands.contains(.accept(second.id)) }
    let pool = try #require(view.presenter?.source.pool)
    #expect(pool.id == second.id)
    pool.fail()
    try await eventually { view.presenter == nil }
    #expect(view.onFirstFrame == nil)
  }

  @Test func aRejectedReleaseDuringAReplacementDoesNotDropToTheRing() async throws {
    let first = surfaceOffer()
    let second = surfaceOffer(generation: 2)
    enum Event: Equatable { case accepted(SurfaceGeneration), rejected, finished }
    let (events, signal) = AsyncStream<Event>.makeStream()
    let (grace, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    view.retirementForTesting = (
      wait: {
        signal.yield(.rejected)
        for await _ in grace {}
      },
      finished: { signal.yield(.finished) }
    )
    var decisions = events.makeAsyncIterator()
    connect(first, answer: { command in
      if case .accept(let id) = command {
        signal.yield(.accepted(id))
        return .success(())
      }
      return .failure(.rejected(command: "surface-release", reason: "retired pool"))
    })
    try #require(await decisions.next() == .accepted(first.id))
    let pool = try #require(view.presenter?.source.pool)
    view.signalNewFrame(EngineSurfaceFrame(id: first.id, sequence: 1, slot: 0))
    view.signalNewFrame(EngineSurfaceFrame(id: first.id, sequence: 2, slot: 1))
    try #require(await decisions.next() == .rejected)
    #expect(view.presenter?.source.pool === pool)

    connect(second, answer: { command in
      if case .accept(let id) = command { signal.yield(.accepted(id)) }
      return .success(())
    })
    try #require(await decisions.next() == .accepted(second.id))
    release.finish()
    try #require(await decisions.next() == .finished)
    #expect(view.presenter?.source.pool?.id == second.id)
    #expect(!log.commands.contains(.fallback(first.id)))
    #expect(!log.commands.contains(.fallback(second.id)))
  }

  @Test func aRejectionThatNothingExplainsFallsBack() async throws {
    let offer = surfaceOffer()
    view.retirementGrace = .milliseconds(50)
    connect(offer, answer: { command in
      if case .accept = command { return .success(()) }
      return .failure(.rejected(command: "surface-release", reason: "unknown lease"))
    })
    try await eventually { log.commands.contains(.accept(offer.id)) }
    view.signalNewFrame(EngineSurfaceFrame(id: offer.id, sequence: 1, slot: 0))
    view.signalNewFrame(EngineSurfaceFrame(id: offer.id, sequence: 2, slot: 1))
    try await eventually { log.commands.contains(.fallback(offer.id)) }
    #expect(view.presenter == nil)
  }

  @Test func aLostConnectionFallsBackAtOnce() async throws {
    let offer = surfaceOffer()
    view.retirementGrace = .seconds(3600)
    connect(offer, answer: { _ in .failure(.disconnected) })
    try await eventually { log.commands.contains(.fallback(offer.id)) }
    #expect(view.presenter == nil)
  }

  private static let layout = FrameLayout(
    generation: 1, width: 64, height: 64, bytesPerRow: 256, pixelFormat: .bgra)

  private func mapRing() throws {
    try withFrameMemory(Self.layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: Self.layout)
    }
  }

  @Test func neitherPanelTransportProvidesCaptureFrames() throws {
    #expect(view.captureSource == nil)
    try mapRing()
    #expect(view.captureSource == nil)
    let device = try #require(MTLCreateSystemDefaultDevice())
    let pool = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: device, send: log.append)
    view.install(pool)
    view.signalNewFrame(EngineSurfaceFrame(id: pool.id, sequence: 1, slot: 0))
    #expect(view.captureSource == nil)
    view.captureSource?.lendStill { _ in Issue.record("The panel lent a screenshot") }
    view.captureSource?.onFrame = { _ in Issue.record("The panel recorded a frame") }
    #expect(view.onFrame == nil)
    #expect(pool.hasFrame)
    #expect(log.commands.isEmpty)
    view.fallback(from: pool.id)
    #expect(view.captureSource == nil)
  }

  /// The engine takes an open offer back when it announces a layout, and makes
  /// another. A fallback for the old one would take that one back too.
  @Test func anOfferThatALayoutOvertookEndsWithoutAWord() async throws {
    let offer = surfaceOffer()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    connect(offer, using: { device, send in
      gate.wait()
      return try SurfaceFrames(
        offer, handles: surfaceSlots() as CFArray, device: device, send: send)
    })
    try mapRing()
    gate.signal()
    try await eventually { view.fetching.isEmpty }
    // Discard and removal from fetching happen in the same main actor turn.
    #expect(log.commands.isEmpty)
    #expect(ring != nil)
  }

  /// Rule 21. A new event stream sends the layout and then the open offer again,
  /// but rule 5 lets the surfaces be fetched only once.
  @Test func aRepeatedOfferWaitsForTheFetchUnderWay() async throws {
    let offer = surfaceOffer()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    connect(offer, using: { device, send in
      gate.wait()
      return try SurfaceFrames(
        offer, handles: surfaceSlots() as CFArray, device: device, send: send)
    })
    try mapRing()
    connect(offer, using: { _, _ in
      Issue.record("Fetched a repeated offer twice")
      throw FrameDisplayError.invalidLayout
    })
    #expect(view.fetching == [offer.id])
    #expect(log.commands.isEmpty)
    gate.signal()
    try await eventually { view.presenter?.source.pool?.id == offer.id }
    #expect(log.commands == [.accept(offer.id)])
  }

  /// The engine frees the ring once a window has surfaces. A view that kept it
  /// mapped would hold on to three whole frames for nothing.
  @Test func theRingGoesOnceThePoolIsOnScreen() async throws {
    try mapRing()
    let old = Weak(ring)
    let offer = surfaceOffer()
    connect(offer)
    try await eventually { log.commands == [.accept(offer.id)] }
    #expect(old.ring != nil)
    view.presentation(of: try #require(view.presenter), displayed: true)
    try await eventually { old.ring == nil }
    #expect(view.presenter?.source.pool?.id == offer.id)
  }

  @Test func aStillPinsAWaitingFrameWithoutARefresh() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: device, send: log.append)
    view.install(frames)
    let waiting = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 1)
    view.signalNewFrame(waiting)
    view.visibility = { true }
    let log = log
    let read = try await bounded { @MainActor in
      await withCheckedContinuation { continuation in
        view.lendStill { frame in
          frames.discardPending(retiring: false)
          continuation.resume(returning: frame != nil && log.commands.isEmpty)
        }
      }
    }
    #expect(read)
    try await eventually { log.commands == [.release(waiting)] }
  }

  @Test func aReleasedSlotIsOnlySafeWhileUnsubscribed() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: device, send: log.append)
    view.install(frames)
    let frame = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 0)
    view.signalNewFrame(frame)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
    descriptor.usage = .renderTarget
    let destination = try #require(device.makeTexture(descriptor: descriptor))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    #expect(frames.encode(to: destination, commands: commands) == 1)
    try await bounded { @MainActor in
      await withCheckedContinuation { continuation in
        commands.addCompletedHandler { _ in continuation.resume() }
        commands.commit()
      }
    }
    func hasPicture() async throws -> Bool {
      try await bounded { @MainActor in
        await withCheckedContinuation { continuation in
          view.lendStill { continuation.resume(returning: $0 != nil) }
        }
      }
    }
    // The view is off screen, but its event stream still names the display.
    #expect(try await !hasPicture())
    view.didUnsubscribe()
    #expect(try await hasPicture())
    #expect(log.commands == [.release(frame)])
    view.willSubscribe()
    #expect(try await !hasPicture())
    view.visibility = { true }
    view.stillPatience = .zero
    let visiblePicture = try await hasPicture()
    #expect(!visiblePicture)
    #expect(log.commands == [.release(frame), .refresh(frames.id)])
  }

  @Test func aStillDoesNotFollowTheWindowToAnotherLayout() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: device, send: log.append)
    view.install(frames)
    view.visibility = { true }
    view.stillPatience = .seconds(3600)
    let answers = Mutex<[Bool]>([])
    view.lendStill { frame in answers.withLock { $0.append(frame != nil) } }
    #expect(log.commands == [.refresh(frames.id)])
    try mapRing()
    try await eventually { answers.withLock { $0 } == [false] }
  }

  /// The read runs on the serial render queue after draws already submitted.
  /// It says nothing about later draws or completion on the GPU.
  private func drainRenders() async throws {
    try await bounded { @MainActor in
      await withCheckedContinuation { continuation in // test-wait-ok The enclosing bounded call ends this.
        view.lendNewestFrame { _ in continuation.resume() }
      }
    }
  }

  /// The slot of the last frame may be the one the producer writes next.
  @Test func aScreenshotTakesAFrameThatIsStillLent() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    try DetachedLayer(device, size: 64).requireDrawables()
    let slots = surfaceSlots()
    for (index, slot) in slots.enumerated() {
      #expect(slot.lock(options: [], seed: nil) == KERN_SUCCESS)
      memset(slot.baseAddress, Int32(10 * (index + 1)), slot.allocationSize)
      #expect(slot.unlock(options: [], seed: nil) == KERN_SUCCESS)
    }
    let handles = slots as CFArray
    let offer = surfaceOffer()
    let frames = try SurfaceFrames(offer, handles: handles, device: device, send: log.append)
    view.install(frames)
    view.visibility = { true }
    view.stillPatience = .seconds(3600)
    view.signalNewFrame(EngineSurfaceFrame(id: offer.id, sequence: 1, slot: 0))
    let shown = EngineSurfaceFrame(id: offer.id, sequence: 1, slot: 0)
    try await eventually { log.commands.contains(.release(shown)) }

    // The last frame has gone back, so the picture is asked for again.
    let taken = Mutex<[UInt8]>([])
    let log = log
    let next = EngineSurfaceFrame(id: offer.id, sequence: 2, slot: 2)
    view.lendStill { frame in
      let isLent = !log.commands.contains(.release(next))
      let pixel = frame?.pixels.load(as: UInt8.self) ?? 0
      taken.withLock { $0.append(isLent ? pixel : 1) }
    }
    #expect(log.commands.contains(.refresh(offer.id)))
    try await drainRenders()
    #expect(taken.withLock { $0 }.isEmpty)
    view.signalNewFrame(next)
    try await eventually { !taken.withLock { $0 }.isEmpty }
    // Once, with the pixels of the third slot.
    view.signalNewFrame(EngineSurfaceFrame(id: offer.id, sequence: 3, slot: 1))
    try await drainRenders()
    #expect(taken.withLock { $0 } == [30])
  }

  @Test func aScreenshotDoesNotWaitForASilentProducer() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let offer = surfaceOffer()
    view.install(
      try SurfaceFrames(
        offer, handles: surfaceSlots() as CFArray, device: device, send: log.append))
    let answers = Mutex<[Bool]>([])
    let note: @Sendable (LentFrame?) -> Void = { frame in
      answers.withLock { $0.append(frame != nil) }
    }
    // Hidden, nothing is asked. No frame has come yet, so there is none to lend.
    view.lendStill(note)
    try await eventually { answers.withLock { $0 } == [false] }
    #expect(log.commands.isEmpty)
    view.visibility = { true }
    view.stillPatience = .milliseconds(10)
    view.lendStill(note)
    try await eventually { answers.withLock { $0 } == [false, false] }
  }

  @Test func retriesReuseOneLinkAndPauseItBetweenMisses() throws {
    try mapRing()
    view.visibility = { true }
    let presenter = try #require(view.presenter)
    #expect(view.retryLink == nil)
    view.presentation(of: presenter, displayed: false)
    let link = try #require(view.retryLink)
    #expect(!link.isPaused)
    view.retryPresentation()
    #expect(link.isPaused)
    view.presentation(of: presenter, displayed: false)
    #expect(view.retryLink === link)
    #expect(!link.isPaused)
    view.presentation(of: presenter, displayed: true)
    #expect(link.isPaused)
    try mapRing()
    view.presentation(of: try #require(view.presenter), displayed: false)
    #expect(view.retryLink === link)
    #expect(!link.isPaused)
    view.releaseLayout()
    #expect(link.isPaused)
  }

  @Test func aVisibleRingRetriesTheLastChangeWithoutAnotherSignal() async throws {
    try withFrameMemory(Self.layout) { name, base in
      try view.map(sharedMemoryName: name, layout: Self.layout)
      base.storeBytes(of: UInt64(1).littleEndian, toByteOffset: 48, as: UInt64.self)
    }
    let presenter = try #require(view.presenter)
    view.presentation(of: presenter, displayed: true)
    view.onFirstFrame = { Issue.record("The layer was already visible") }
    // Before the first real draw, make any drawable the detached layer
    // supplies the wrong size. A missing drawable is also a miss.
    presenter.layer.drawableSize = CGSize(width: 32, height: 32)
    view.visibility = { true }
    view.signalNewFrame()
    try await eventually { view.retryLink != nil }
    let link = try #require(view.retryLink)
    view.retryPresentation()
    #expect(link.isPaused)
    // The retry encounters the same mismatch without a second frame signal.
    try await eventually { !link.isPaused }
    view.presentation(of: presenter, displayed: true)
    view.visibility = { false }
    view.retryPresentation()
    view.presentation(of: presenter, displayed: false)
    #expect(link.isPaused)
    view.releaseLayout()
    view.visibility = { true }
    view.presentation(of: presenter, displayed: false)
    #expect(link.isPaused)
  }

  @Test func anEarlierSurfaceSuccessDoesNotCancelANewerMiss() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: device, send: log.append)
    view.install(frames)
    let presenter = try #require(view.presenter)
    view.visibility = { true }
    // Frame 2 found no drawable. Its lease is still waiting when frame 1 reports success.
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 1)))
    view.presentation(of: presenter, displayed: false)
    let link = try #require(view.retryLink)
    view.presentation(of: presenter, displayed: presenter.settle(1, sequence: 1))
    #expect(!link.isPaused)
    #expect(frames.hasFrame)
    #expect(log.commands.isEmpty)
  }

  @Test func anEarlierRingSuccessDoesNotCancelANewerMiss() throws {
    try mapRing()
    let presenter = try #require(view.presenter)
    view.visibility = { true }
    let first = presenter.ringOutcome { _ in }
    let latest = presenter.ringOutcome { _ in }
    latest(.failed)
    view.presentation(of: presenter, displayed: false)
    let link = try #require(view.retryLink)
    first(.completed)
    first(.presented(1))
    view.presentation(of: presenter, displayed: true)
    #expect(!link.isPaused)
    view.retryPresentation()
    #expect(link.isPaused)
  }

  @Test(arguments: [false, true])
  func aFailedRingCopyNeverCountsAsShown(drawableFirst: Bool) throws {
    try mapRing()
    let presenter = try #require(view.presenter)
    let outcomes = Mutex<[Bool]>([])
    let report: @Sendable (Bool) -> Void = { value in outcomes.withLock { $0.append(value) } }
    let earlier = presenter.ringOutcome(report)
    let failed = presenter.ringOutcome(report)
    for _ in 1..<FramePresenter.unreportedLimit { _ = presenter.settle(0, sequence: nil) }
    if drawableFirst {
      failed(.presented(0))
      #expect(outcomes.withLock { $0.isEmpty })
    }
    failed(.failed)
    #expect(outcomes.withLock { $0 } == [false])
    if !drawableFirst { failed(.presented(0)) }
    #expect(outcomes.withLock { $0 } == [false])
    earlier(.completed)
    earlier(.presented(1))
    #expect(outcomes.withLock { $0 } == [false, true])
    #expect(presenter.missedRingFrame)
  }

  @Test(arguments: [false, true])
  func unreportedRingFramesNeedSuccessfulCopies(drawableFirst: Bool) throws {
    try mapRing()
    let presenter = try #require(view.presenter)
    let outcomes = Mutex<[Bool]>([])
    for i in 1...FramePresenter.unreportedLimit {
      let attempt = presenter.ringOutcome { value in outcomes.withLock { $0.append(value) } }
      attempt(drawableFirst ? .presented(0) : .completed)
      #expect(outcomes.withLock { $0.count } == i - 1)
      attempt(drawableFirst ? .completed : .presented(0))
      #expect(outcomes.withLock { $0.last } == (i == FramePresenter.unreportedLimit))
    }
    #expect(!presenter.missedRingFrame)
  }

  @Test func onlyTheLatestRingDrawCanRequestARetry() throws {
    try mapRing()
    let presenter = try #require(view.presenter)
    let outcomes = Mutex<[Bool]>([])
    let report: @Sendable (Bool) -> Void = { value in outcomes.withLock { $0.append(value) } }
    let first = presenter.ringOutcome(report)
    let second = presenter.ringOutcome(report)
    first(.failed)
    #expect(!presenter.missedRingFrame)
    second(.failed)
    second(.failed)
    #expect(presenter.missedRingFrame)
    let third = presenter.ringOutcome(report)
    third(.presented(1))
    third(.completed)
    third(.failed)
    #expect(!presenter.missedRingFrame)
    #expect(outcomes.withLock { $0 } == [false, true])
  }

  @Test func replacementKeepsThePictureUntilTheNextLayerDraws() async throws {
    try mapRing()
    let first = try #require(view.presenter)
    view.presentation(of: first, displayed: true)
    try mapRing()
    let next = try #require(view.presenter)
    #expect(first.layer.superlayer === view.layer && !first.layer.isHidden)
    view.presentation(of: next, displayed: true)
    #expect(first.layer.isHidden && !next.layer.isHidden)
    try await eventually { first.layer.superlayer == nil }
    #expect(next.layer.superlayer === view.layer)
    view.blank()
    #expect(next.layer.isHidden)
    try await eventually { next.layer.superlayer == nil }
    #expect(view.presenter?.layer.superlayer === view.layer)
  }

  @Test func blankingHidesTheLayerUntilAnActiveDrawLetsGo() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    try DetachedLayer(device, size: 64).requireDrawables()
    let frames = try SurfaceFrames(
      surfaceOffer(), handles: surfaceSlots() as CFArray, device: device, send: log.append)
    view.install(frames)
    let old = try #require(view.presenter?.layer)
    let gate = DispatchSemaphore(value: 0)
    let drawing = Mutex(false)
    view.visibility = { true }
    view.onFrame = { _ in
      drawing.withLock { $0 = true }
      gate.wait()
    }
    let frame = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 0)
    do {
      defer { gate.signal() }
      view.signalNewFrame(frame)
      try await eventually { drawing.withLock { $0 } }
      view.onFrame = nil
      // Code that waited here for the draw would hold the main thread, and the
      // defer above could never run. A thread of its own lets the draw go.
      let returned = DispatchSemaphore(value: 0)
      Thread.detachNewThread {
        if returned.wait(timeout: .now() + 45) == .timedOut { gate.signal() } // test-wait-ok Only the thread made for this waits.
      }
      let start = ContinuousClock.now
      view.blank()
      // Give a detach posted straight to the main queue a chance to run.
      await withCheckedContinuation { continuation in // test-wait-ok The main queue resumes this, and the test runs there.
        DispatchQueue.main.async { continuation.resume() }
      }
      returned.signal()
      #expect(start.duration(to: .now) < .seconds(45), "Blanking waited for the draw.")
      #expect(old.isHidden && old.superlayer === view.layer)
      #expect(log.commands.isEmpty)
    }
    try await eventually { old.superlayer == nil && log.commands.contains(.release(frame)) }
    #expect(log.commands == [.release(frame)])
    #expect(view.presenter?.layer.superlayer === view.layer)
  }

  @Test func layoutNeverWritesTheDrawableSize() throws {
    let offer = surfaceOffer()
    let device = try #require(MTLCreateSystemDefaultDevice())
    view.install(
      try SurfaceFrames(offer, handles: surfaceSlots() as CFArray, device: device) { _ in })
    let layer = try #require(view.presenter?.layer)
    #expect(layer.drawableSize == CGSize(width: 64, height: 64))
    // Any write from the main thread would replace this value.
    layer.drawableSize = CGSize(width: 48, height: 48)
    view.setFrameSize(NSSize(width: 300, height: 200))
    view.layout()
    #expect(layer.frame.size == CGSize(width: 200, height: 200))
    #expect(layer.drawableSize == CGSize(width: 48, height: 48))
  }

  @Test func tellsTheProducerWhenThereIsNoMetal() {
    let view = FrameDisplayView(frame: .zero, commandQueue: nil)
    let offer = surfaceOffer()
    let log = log
    view.connect(
      offer, post: { command, _ in log.append(command) },
      using: { _, _ in throw FrameDisplayError.metalUnavailable })
    #expect(log.commands == [.fallback(offer.id)])
  }
}
