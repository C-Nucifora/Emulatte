import Foundation
import Testing

@testable import EngineClient

/// Swift Testing cannot call a mutating method inside `#expect`.
private final class Asking {
  private var request: SurfaceRequest

  init(window: Int) { request = SurfaceRequest(window: window) }

  func found(session: UUID) -> SurfaceCommand? { request.found(session: session) }
  func found(features: Set<String>) -> SurfaceCommand? { request.found(features: features) }
  func visible(_ value: Bool, hasSurfaces: Bool = false) -> SurfaceCommand? {
    request.visibilityChanged(visible: value, hasSurfaces: hasSurfaces)
  }
  func session(for pool: SurfaceGeneration) -> UUID? { request.session(for: pool) }
}

@Suite("Asking for surface frames")
struct SurfaceRequestTests {
  private let session = UUID()
  private let modern: Set<String> = [
    "stats", "subscribe-displays", "surfaces", "surface-subscriptions",
  ]

  private func pool(window: UInt64) -> SurfaceGeneration {
    SurfaceGeneration(window: window, generation: 1, pool: UUID())
  }

  /// The two words, each present or absent: four engines. Only the one with both is asked.
  @Test(arguments: [false, true], [false, true])
  func asksOnlyAnEngineThatListsBothWords(surfaces: Bool, subscriptions: Bool) {
    var features: Set<String> = ["stats", "subscribe-displays"]
    if surfaces { features.insert("surfaces") }
    if subscriptions { features.insert("surface-subscriptions") }
    let asks = surfaces && subscriptions
    let expected: SurfaceCommand? = asks ? .enable(window: 3, session: session) : nil
    let owner: UUID? = asks ? session : nil

    let window = Asking(window: 3)
    #expect(window.found(session: session) == nil)
    #expect(window.found(features: features) == expected)
    // Without the request, an offer is not this window's to take.
    #expect(window.session(for: pool(window: 3)) == owner)
    #expect(window.visible(true) == nil)
    #expect(window.visible(false) == nil)
    #expect(window.visible(true) == expected)
    #expect(window.visible(true) == nil)
  }

  @Test func aPoolOrAnImportSurvivesHidingWithoutANewRequest() {
    let window = Asking(window: 0)
    #expect(window.found(session: session) == nil)
    #expect(window.found(features: modern) == .enable(window: 0, session: session))
    #expect(window.visible(false, hasSurfaces: true) == nil)
    #expect(window.visible(true, hasSurfaces: true) == nil)
    #expect(window.visible(true) == nil)
    // This time the import failed while the window was hidden.
    #expect(window.visible(false, hasSurfaces: true) == nil)
    #expect(window.visible(true) == .enable(window: 0, session: session))
  }

  @Test func aFirstRequestWhileHiddenDoesNotNeedARetry() {
    let window = Asking(window: 1)
    #expect(window.found(features: modern) == nil)
    #expect(window.visible(false) == nil)
    #expect(window.found(session: session) == .enable(window: 1, session: session))
    #expect(window.visible(true) == nil)
  }

  @Test(arguments: [
    [], ["stats", "subscribe-displays"], ["surface", "Surfaces", "surface-subscription"],
  ] as [Set<String>])
  func anEngineWithoutTheWordsIsNeverAsked(features: Set<String>) {
    let window = Asking(window: 3)
    #expect(window.found(features: features) == nil)
    #expect(window.found(session: session) == nil)
    #expect(window.found(features: modern) == nil)
    // The ring stays the only path, so an offer is not this window's to take.
    #expect(window.session(for: pool(window: 3)) == nil)
  }

  @Test func asksOnceWhenTheSessionComesLast() throws {
    let window = Asking(window: 3)
    #expect(window.found(features: modern) == nil)
    let command = try #require(window.found(session: session))
    #expect(command == .enable(window: 3, session: session))
    #expect(try command.encoded() == "surface-enable 1 3 \(session.uuidString)")
    #expect(window.found(session: session) == nil)
    #expect(window.found(features: modern) == nil)
  }

  @Test func asksOnceWhenTheFeaturesComeLast() {
    let window = Asking(window: 7)
    #expect(window.found(session: session) == nil)
    #expect(window.found(features: modern) == .enable(window: 7, session: session))
    // The event stream reconnected and the features were read again.
    #expect(window.found(features: modern) == nil)
  }

  @Test func androidSystemAsksLikeAnyWindow() {
    let window = Asking(window: 0)
    #expect(window.found(session: session) == nil)
    #expect(window.found(features: modern) == .enable(window: 0, session: session))
  }

  @Test func keepsTheFirstSession() {
    let window = Asking(window: 3)
    #expect(window.found(session: session) == nil)
    #expect(window.found(session: UUID()) == nil)
    #expect(window.found(features: modern) == .enable(window: 3, session: session))
  }

  @Test func takesOnlyItsOwnOffersAndOnlyAfterAsking() {
    let window = Asking(window: 3)
    #expect(window.found(session: session) == nil)
    #expect(window.session(for: pool(window: 3)) == nil)
    #expect(window.found(features: modern) != nil)
    #expect(window.session(for: pool(window: 3)) == session)
    #expect(window.session(for: pool(window: 4)) == nil)
    #expect(window.session(for: pool(window: 0)) == nil)
  }

  @Test(arguments: [-1, 16])
  func aWindowWithoutADisplayNeverAsks(index: Int) {
    let window = Asking(window: index)
    #expect(window.found(session: session) == nil)
    #expect(window.found(features: modern) == nil)
    #expect(window.session(for: pool(window: 16)) == nil)
  }
}
