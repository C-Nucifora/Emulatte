import Foundation
import Testing

@testable import PlayerCore

@Suite("Changes on this Mac", .timeLimit(.minutes(1)))
struct HostChangesTests {
  @Test func aNotificationFromAnyThreadArrivesOnTheMainActor() async {
    let center = NotificationCenter()
    let clock = Notification.Name("clock")
    let zone = Notification.Name("zone")
    let (names, signal) = AsyncStream.makeStream(of: Notification.Name.self)
    var changes: HostChanges? = HostChanges([(center, clock), (center, zone)]) { name in
      MainActor.preconditionIsolated()
      signal.yield(name)
    }
    Thread.detachNewThread { center.post(name: clock, object: nil) }
    var received = names.makeAsyncIterator()
    #expect(await received.next() == clock)
    Thread.detachNewThread { center.post(name: zone, object: nil) }
    #expect(await received.next() == zone)
    withExtendedLifetime(changes) {}
    changes = nil
    center.post(name: clock, object: nil)
    signal.finish()
    #expect(await received.next() == nil)
  }
}
