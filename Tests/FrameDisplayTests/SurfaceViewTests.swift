import AppKit
import EngineClient
import Metal
import Testing

@testable import FrameDisplay

@MainActor
private final class Shown {
  var names = [String]()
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
    view.retirementGrace = .milliseconds(100)
    connect(first, answer: { command in
      if case .accept = command { return .success(()) }
      return .failure(.rejected(command: "surface-release", reason: "retired pool"))
    })
    try await eventually { log.commands.contains(.accept(first.id)) }
    let pool = try #require(view.presenter?.source.pool)
    view.signalNewFrame(EngineSurfaceFrame(id: first.id, sequence: 1, slot: 0))
    view.signalNewFrame(EngineSurfaceFrame(id: first.id, sequence: 2, slot: 1))
    try await Task.sleep(for: .milliseconds(20))
    #expect(view.presenter?.source.pool === pool)

    connect(second)
    try await eventually { log.commands.contains(.accept(second.id)) }
    try await Task.sleep(for: .milliseconds(200))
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
