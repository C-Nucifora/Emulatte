import Foundation
import PlayerCore
import Testing

@testable import AccessibilityBridge

@MainActor
@Suite("Launcher accessibility permission")
struct GrantTests {
  @Test func waitsForReadyAndRejectsAReplacedManager() {
    var record: (UUID, UUID?)?
    let permission = AccessibilityGrant { record }
    var changes = 0
    permission.changed = { changes += 1 }
    let session = UUID()
    let first = UUID()
    permission.refresh()
    record = (session, nil)
    permission.sessionPublished(session)
    #expect(!permission.allows(first))
    #expect(changes == 0)
    record = (session, first)
    permission.refresh()
    #expect(permission.allows(first))
    #expect(changes == 1)
    let next = UUID()
    record = (session, next)
    // An event or a queued action can beat the directory notification.
    #expect(!permission.allows(first))
    #expect(!permission.allows(next))
    permission.refresh()
    #expect(permission.allows(next))
    #expect(changes == 2)
    record = nil
    #expect(!permission.allows(next))
    permission.refresh()
    record = (UUID(), next)
    permission.refresh()
    #expect(permission.current == nil)
    #expect(changes == 3)
  }

  @Test func ignoresAStaleRecordBeforeSessionPublication() {
    let staleSession = UUID()
    let staleGrant = UUID()
    let liveSession = UUID()
    let liveGrant = UUID()
    let resumedGrant = UUID()
    var record: (UUID, UUID?)? = (staleSession, staleGrant)
    let permission = AccessibilityGrant { record }
    var changes = 0
    permission.changed = { changes += 1 }
    permission.refresh()
    #expect(!permission.allows(staleGrant))
    #expect(permission.current == nil)
    #expect(changes == 0)
    record = (staleSession, nil)
    permission.refresh()
    #expect(permission.current == nil)
    #expect(changes == 0)
    record = (liveSession, nil)
    permission.sessionPublished(liveSession)
    #expect(permission.current == nil)
    #expect(changes == 0)
    record = (liveSession, liveGrant)
    permission.refresh()
    #expect(permission.allows(liveGrant))
    #expect(permission.current == liveGrant)
    #expect(changes == 1)
    record = (liveSession, nil)
    permission.refresh()
    record = (liveSession, resumedGrant)
    permission.refresh()
    #expect(permission.allows(resumedGrant))
    #expect(changes == 3)
    let replacement = UUID()
    permission.sessionPublished(replacement)
    record = (replacement, UUID())
    permission.refresh()
    #expect(permission.current == nil)
    #expect(changes == 4)
  }

  @Test func rejectsAReplacedManagerBeforeObservingTheOriginalSession() {
    let original = UUID()
    let replaced = UUID()
    let replacedGrant = UUID()
    var record: (UUID, UUID?)?
    let permission = AccessibilityGrant(session: original) { record }
    var changes = 0
    permission.changed = { changes += 1 }
    permission.refresh()
    record = (replaced, replacedGrant)
    permission.refresh()
    #expect(!permission.allows(replacedGrant))
    #expect(permission.current == nil)
    #expect(changes == 0)
    let recreated = AccessibilityGrant(session: original) { record }
    recreated.refresh()
    #expect(!recreated.allows(replacedGrant))
    #expect(recreated.current == nil)
    let unpublished = AccessibilityGrant { record }
    unpublished.refresh()
    #expect(!unpublished.allows(replacedGrant))
    #expect(unpublished.current == nil)
  }

  @Test func inactiveSettingsNeverStartTheStream() async {
    let stream = AccessibilityStream { Issue.record("Started sharing without an active feature.") }
    stream.update(voiceOver: false, switchControl: false)
    #expect(stream.idle && !stream.active)
    // Withdrawing a saved permission restarts the gate, even with both features off.
    stream.restart()
    await Task.yield()
    stream.setPaused(true)
    #expect(!stream.idle && !stream.active)
    stream.setPaused(false)
    #expect(stream.idle)
    stream.stop()
    #expect(!stream.idle && !stream.active)
  }

  @Test func pauseCancelsARetryAndRejectionEndsTheNextAttempt() async throws {
    let (events, sink) = AsyncStream.makeStream(of: String.self)
    var attempts = 0
    let stream = AccessibilityStream(
      reset: { sink.yield("reset") },
      retry: { sink.yield("retry") },
      run: {
        attempts += 1
        if attempts == 1 { throw GuestAccessibilityError.busy }
        throw GuestAccessibilityError.rejected
      })
    defer { stream.stop() }
    stream.update(voiceOver: false, switchControl: true)
    let transient = try await nextEvent(events)
    #expect(transient == "retry")
    stream.setPaused(true)
    let paused = try await nextEvent(events)
    #expect(paused == "reset")
    stream.setPaused(false)
    let rejected = try await nextEvent(events)
    #expect(rejected == "reset")
    #expect(attempts == 2)
  }

  @Test func onlyConfirmedUnsupportedOperationsNeedAnUpdate() {
    #expect(AccessibilitySession.failureState(GuestAccessibilityError.unsupported) == .unsupported)
    #expect(AccessibilitySession.failureState(GuestError.invalidReply) == .failed)
    #expect(AccessibilitySession.failureState(GuestAccessibilityError.rejected) == .failed)
    #expect(AccessibilitySession.failureState(GuestAccessibilityError.refused) == .failed)
  }

  @Test func aRevokedStreamWaitsForAnotherExplicitStart() async throws {
    let (events, sink) = AsyncStream.makeStream(of: String.self)
    var attempts = 0
    let stream = AccessibilityStream(
      reset: { sink.yield("reset") },
      run: {
        attempts += 1
        throw GuestAccessibilityError.revoked
      })
    defer { stream.stop() }
    stream.update(voiceOver: true, switchControl: false)
    let first = try await nextEvent(events)
    #expect(first == "reset")
    stream.update(voiceOver: true, switchControl: true)
    stream.restart()
    let stopped = try await nextEvent(events)
    let second = try await nextEvent(events)
    #expect(stopped == "reset" && second == "reset")
    #expect(attempts == 2)
  }
}
