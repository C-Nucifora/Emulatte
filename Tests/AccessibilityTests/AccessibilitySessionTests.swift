import Foundation
import PlayerCore
import Testing

@testable import AccessibilityBridge

@MainActor
@Suite("Android accessibility sharing")
struct AccessibilitySessionTests {
  @MainActor
  private final class Guest {
    var needed = false
    var status = GuestAccessibilityStatus(
      instance: UUID(), revision: UUID(), revoked: false, enabled: false)
    var unavailable = false
    var reads = 0
    var prompts = 0
    var revisions: [UUID] = []
    var published: UUID?
    let events = AsyncStream.makeStream(of: String.self)
    let disconnect = AsyncStream.makeStream(of: Bool.self)

    func session(_ consent: AccessibilityConsent) -> AccessibilitySession {
      AccessibilitySession(
        consent: consent, features: { (self.needed, false) },
        read: {
          self.reads += 1
          if self.unavailable {
            if !self.needed { self.events.continuation.yield("unavailable") }
            throw GuestAccessibilityError.unavailable
          }
          return self.status
        },
        open: { revision, _, ready in
          self.revisions.append(revision)
          try await ready()
          self.events.continuation.yield("ready")
          for await revoked in self.disconnect.stream {
            if revoked { throw GuestAccessibilityError.revoked }
            return
          }
        },
        publish: { self.published = $0 },
        ask: {
          self.prompts += 1
          return true
        },
        dismiss: { self.events.continuation.yield("reset") })
    }
  }

  @Test(arguments: [false, true])
  func withdrawalRequiresAnExplicitRequest(liveEvent: Bool) async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let consent = AccessibilityConsent(managedInstance: UUID(), defaults: defaults)
    let guest = Guest()
    let session = guest.session(consent)
    defer { session.stop() }
    var events = guest.events.stream.makeAsyncIterator()
    await session.inspectPermission()
    #expect(session.state == .inactive && !session.canTurnOff)
    #expect(guest.reads == 0 && guest.prompts == 0 && guest.revisions.isEmpty)

    guest.needed = true
    session.stream.refresh()
    let ready = await events.next()
    #expect(ready == "ready" && session.state == .sharing)
    let grant = try #require(guest.published)
    let launcher = AccessibilityGrant(session: guest.status.instance) {
      (guest.status.instance, guest.published)
    }
    launcher.refresh()
    #expect(launcher.allows(grant))
    let first = guest.status.revision
    guest.status = GuestAccessibilityStatus(
      instance: guest.status.instance, revision: UUID(), revoked: true, enabled: true)
    guest.disconnect.continuation.yield(liveEvent)
    _ = await events.next()
    #expect(guest.published == nil && !launcher.allows(grant))
    if !liveEvent { _ = await events.next() }  // Retry reads the revoked status.
    #expect(session.state == .revoked && !session.canTurnOff)
    #expect(consent.grant == nil && !consent.ready(attempt: grant))
    launcher.refresh()
    #expect(launcher.current == nil)

    guest.needed = false
    session.stream.refresh()
    _ = await events.next()
    #expect(session.state == .revoked && !session.canRequest)
    session.requestPermission()
    guest.needed = true
    session.stream.refresh()
    _ = await events.next()
    #expect(session.state == .revoked && session.canRequest)
    #expect(guest.prompts == 1 && guest.revisions == [first])

    session.requestPermission()
    _ = await events.next()  // The explicit restart clears the previous attempt.
    let resumed = await events.next()
    #expect(resumed == "ready" && session.state == .sharing)
    #expect(guest.prompts == 2 && guest.revisions == [first, guest.status.revision])
    #expect(guest.published != nil && guest.published != grant && !launcher.allows(grant))
  }

  @Test(arguments: [false, true])
  func unavailableKeepsApprovalAndRetries(needed: Bool) async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let guest = Guest()
    let status = guest.status
    guest.status = GuestAccessibilityStatus(
      instance: status.instance, revision: status.revision, revoked: false)
    defaults.set(status.revision.uuidString, forKey: "accessibilitySharing.attached.\(status.instance)")
    let consent = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    let session = guest.session(consent)
    defer { session.stop() }
    guest.needed = needed
    guest.unavailable = true
    var events = guest.events.stream.makeAsyncIterator()
    let inspection = Task { await session.inspectPermission() }
    if needed { session.stream.refresh() }
    _ = await events.next()
    #expect(session.state == .unavailable && !session.canRequest)
    #expect(guest.published == nil && guest.prompts == 0 && guest.revisions.isEmpty)
    guest.unavailable = false
    await inspection.value
    if !needed {
      #expect(session.state == .inactive && session.canTurnOff)
      #expect(guest.revisions.isEmpty)
      guest.needed = true
      session.stream.refresh()
    }
    let ready = await events.next()
    #expect(ready == "ready" && session.state == .sharing)
    #expect(guest.prompts == 0 && guest.revisions == [status.revision])
    guest.needed = false
    session.stream.refresh()
    #expect(session.state == .inactive && session.canTurnOff && guest.published == nil)
  }
}
