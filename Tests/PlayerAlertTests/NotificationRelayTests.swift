import TestSupport
import Testing

@testable import Emulatte

@MainActor
struct NotificationRelayTests {
  @Test func turnOnCanRetryIfNoWatchStarted() async throws {
    let relay = NotificationRelay()
    // A failed save returns without starting a watch or changing the run.
    let started = relay.beginEnabling { _ in }
    let first = try #require(started)
    let duplicate = relay.beginEnabling { _ in }
    #expect(duplicate == nil)
    try await bounded { await first.value }
    #expect(!relay.enabled)
    #expect(relay.status == "Android notifications are off.")
    let retry = relay.beginEnabling { _ in }
    let second = try #require(retry)
    try await bounded { await second.value }
  }
}
