import Foundation
import Testing

@testable import EngineClient

@Suite("Session routes")
struct SessionRoutesTests {
  private struct Failed: Error {}

  /// As the manager does it: the route first, then steps that can fail.
  private func start(
    _ session: String, _ route: EngineRoute, failing: Bool
  ) throws -> SessionRoutes.Registration {
    let registration = SessionRoutes.Registration(route, for: session)
    #expect(SessionRoutes.route(for: session) == route)
    if failing { throw Failed() }
    return registration
  }

  @Test func aFailedStartLeavesNoRouteAndNoChannel() throws {
    let session = UUID().uuidString
    weak var left: EngineChannel?
    do {
      let (channel, engineEnd) = try EngineChannel.make()
      left = channel
      #expect(throws: Failed.self) { _ = try start(session, .passed(channel), failing: true) }
      channel.close()
      withExtendedLifetime(engineEnd) {}
    }
    #expect(SessionRoutes.route(for: session) == nil)
    #expect(left == nil)
  }

  @Test func aRouteLastsAsLongAsItsRegistration() throws {
    let session = UUID().uuidString
    var first: SessionRoutes.Registration? = try start(session, .runtime("/a"), failing: false)
    // A launcher that opens again has a new link before the old one is gone.
    let second = SessionRoutes.Registration(.runtime("/b"), for: session)
    first = nil
    #expect(first == nil && SessionRoutes.route(for: session) == .runtime("/b"))
    withExtendedLifetime(second) {}
  }
}
