import Foundation
import PlayerCore
import Testing
import TestSupport

@testable import AccessibilityBridge

/// These event streams have one reader. A timeout cancels its pending read,
/// but the test must still stop the session that produces the events.
func nextEvent(_ events: AsyncStream<String>) async throws -> String? {
  try await bounded {
    var iterator = events.makeAsyncIterator()
    return await iterator.next()
  }
}

@MainActor
@Suite("Android accessibility sharing")
struct AccessibilitySessionTests {
  @MainActor
  private final class Guest {
    var needed = false
    var allow = true
    var status = GuestAccessibilityStatus(
      instance: UUID(), revision: UUID(), revoked: false, enabled: false)
    var failure: (any Error)?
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
          if let failure = self.failure {
            if !self.needed { self.events.continuation.yield("unavailable") }
            throw failure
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
        ask: { instance in
          #expect(instance == self.status.instance)
          self.prompts += 1
          return self.allow
        },
        dismiss: { self.events.continuation.yield("reset") })
    }
  }

  enum BeforeStop: CaseIterable { case allowed, declined, disabledInAndroid }

  @Test(arguments: BeforeStop.allCases)
  func reopeningWithVoiceOverOnRespectsTheSavedChoice(_ beforeStop: BeforeStop) async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let id = UUID()
    let first = Guest()
    first.needed = true
    first.allow = beforeStop != .declined
    // Another managed instance can have the same guest identity.
    let otherKey = "accessibilitySharing.\(UUID()).\(first.status.instance)"
    defaults.set(first.status.revision.uuidString, forKey: otherKey)

    let oldGrant: UUID?
    do {
      let session = first.session(AccessibilityConsent(managedInstance: id, defaults: defaults))
      defer { session.stop() }
      session.stream.refresh()
      let event = try await nextEvent(first.events.stream)
      #expect(event == (first.allow ? "ready" : "reset"))
      #expect(first.prompts == 1)
      #expect(first.revisions == (first.allow ? [first.status.revision] : []))
      oldGrant = first.published
      #expect((oldGrant != nil) == first.allow)
    }
    #expect(first.published == nil)

    let reopened = Guest()
    reopened.needed = true
    reopened.status = first.status
    if beforeStop == .disabledInAndroid {
      // Android saved the removal but the socket closed before the revoked event arrived.
      reopened.status = GuestAccessibilityStatus(
        instance: first.status.instance, revision: UUID(), revoked: true, enabled: false)
    }
    let session = reopened.session(AccessibilityConsent(managedInstance: id, defaults: defaults))
    defer { session.stop() }
    session.stream.refresh()
    let event = try await nextEvent(reopened.events.stream)
    #expect(reopened.reads == 1 && reopened.prompts == 0)
    #expect(defaults.string(forKey: otherKey) == first.status.revision.uuidString)
    if beforeStop == .allowed {
      #expect(event == "ready" && session.state == .sharing)
      #expect(reopened.revisions == [first.status.revision])
      #expect(reopened.published != nil && reopened.published != oldGrant)
    } else {
      #expect(event == "reset" && session.state == (beforeStop == .declined ? .off : .revoked))
      #expect(reopened.revisions.isEmpty && reopened.published == nil)
      #expect(session.canRequest)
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
    let events = guest.events.stream
    try await bounded { await session.inspectPermission() }
    #expect(session.state == .inactive && !session.canTurnOff)
    #expect(guest.reads == 0 && guest.prompts == 0 && guest.revisions.isEmpty)

    guest.needed = true
    session.stream.refresh()
    let ready = try await nextEvent(events)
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
    _ = try await nextEvent(events)
    #expect(guest.published == nil && !launcher.allows(grant))
    if !liveEvent { _ = try await nextEvent(events) }  // Retry reads the revoked status.
    #expect(session.state == .revoked && !session.canTurnOff)
    #expect(consent.grant == nil && !consent.ready(attempt: grant))
    launcher.refresh()
    #expect(launcher.current == nil)

    guest.needed = false
    session.stream.refresh()
    _ = try await nextEvent(events)
    #expect(session.state == .revoked && !session.canRequest)
    session.requestPermission()
    guest.needed = true
    session.stream.refresh()
    _ = try await nextEvent(events)
    #expect(session.state == .revoked && session.canRequest)
    #expect(guest.prompts == 1 && guest.revisions == [first])

    session.requestPermission()
    _ = try await nextEvent(events)  // The explicit restart clears the previous attempt.
    let resumed = try await nextEvent(events)
    #expect(resumed == "ready" && session.state == .sharing)
    #expect(guest.prompts == 2 && guest.revisions == [first, guest.status.revision])
    #expect(guest.published != nil && guest.published != grant && !launcher.allows(grant))
  }

  @Test(arguments: [false, true])
  func pausingOffersAResumeStepWithEitherFeatureState(needed: Bool) async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let guest = Guest()
    guest.needed = needed
    guest.status = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: true)
    let session = guest.session(AccessibilityConsent(managedInstance: nil, defaults: defaults))
    defer { session.stop() }
    let events = guest.events.stream
    session.setPaused(true)
    session.stream.refresh()
    #expect(session.state == .paused && !session.canRequest)
    session.requestPermission()
    try await bounded { await session.inspectPermission() }
    #expect(guest.reads == 0)
    _ = try await nextEvent(events)
    _ = try await nextEvent(events)
    session.setPaused(false)
    _ = try await nextEvent(events)
    #expect(session.state == (needed ? .revoked : .inactive))
    #expect(guest.prompts == 0 && guest.revisions.isEmpty)
  }

  @Test(arguments: [false, true])
  func repeatedFailuresOfferRecoveryAndStopSharingEndsRetries(busy: Bool) async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let id = UUID()
    let guest = Guest()
    let key = "accessibilitySharing.\(id).\(guest.status.instance)"
    defaults.set(guest.status.revision.uuidString, forKey: key)
    guest.needed = true
    if busy { guest.failure = GuestAccessibilityError.busy }
    else { guest.failure = POSIXError(.ECONNRESET) }
    let session = guest.session(AccessibilityConsent(managedInstance: id, defaults: defaults))
    defer { session.stop() }
    let events = guest.events.stream
    session.stream.refresh()
    for failure in 1...3 {
      _ = try await nextEvent(events)
      #expect(session.state == (failure == 3 ? .unavailable : .checking))
    }
    session.turnOff()
    _ = try await nextEvent(events)
    #expect(session.state == .off && !session.canTurnOff && session.canRequest)
    #expect(defaults.string(forKey: key) == "denied")
    #expect(guest.prompts == 0 && guest.revisions.isEmpty)
    guest.failure = nil
    session.requestPermission()
    _ = try await nextEvent(events)
    let ready = try await nextEvent(events)
    #expect(ready == "ready" && guest.prompts == 1)
  }

  @Test func idleInspectionRetriesASocketFailureWhileSettingsIsOpen() async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let guest = Guest()
    guest.failure = POSIXError(.ECONNREFUSED)
    defaults.set("revoked", forKey: "accessibilitySharing.attached.\(guest.status.instance)")
    let session = guest.session(AccessibilityConsent(managedInstance: nil, defaults: defaults))
    defer { session.stop() }
    let events = guest.events.stream
    let inspection = Task { await session.inspectPermission() }
    defer { inspection.cancel() }
    _ = try await nextEvent(events)
    #expect(session.state == .unavailable)
    guest.failure = nil
    try await bounded { await inspection.value }
    #expect(guest.reads == 2 && session.state == .revoked)
    #expect(guest.prompts == 0 && guest.revisions.isEmpty)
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
    guest.failure = GuestAccessibilityError.unavailable
    let events = guest.events.stream
    let inspection = Task { await session.inspectPermission() }
    defer { inspection.cancel() }
    if needed { session.stream.refresh() }
    _ = try await nextEvent(events)
    #expect(session.state == .unavailable && !session.canRequest)
    #expect(guest.published == nil && guest.prompts == 0 && guest.revisions.isEmpty)
    guest.failure = nil
    try await bounded { await inspection.value }
    if !needed {
      #expect(session.state == .inactive && session.canTurnOff)
      #expect(guest.revisions.isEmpty)
      guest.needed = true
      session.stream.refresh()
    }
    let ready = try await nextEvent(events)
    #expect(ready == "ready" && session.state == .sharing)
    #expect(guest.prompts == 0 && guest.revisions == [status.revision])
    guest.needed = false
    session.stream.refresh()
    #expect(session.state == .inactive && session.canTurnOff && guest.published == nil)
  }
}
