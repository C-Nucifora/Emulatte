import Foundation
import Testing

@testable import PlayerCore

@MainActor
@Suite("Android accessibility consent")
struct AccessibilityConsentTests {
  private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    try body(defaults)
  }

  private let first = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)

  @Test func refusalAndInterruptedPromptsSurviveRelaunch() throws {
    try withDefaults { defaults in
      for interrupted in [false, true] {
        let instance = UUID()
        let access = AccessibilityConsent(managedInstance: instance, defaults: defaults)
        let id = access.begin()
        #expect(access.check(first, attempt: id) == .ask)
        #expect(!access.ready(attempt: id))
        if !interrupted { access.answer(false, attempt: id) }
        access.invalidate()
        access.answer(true, attempt: id)
        #expect(!access.ready(attempt: id))
        let next = AccessibilityConsent(managedInstance: instance, defaults: defaults)
        #expect(next.check(first, attempt: next.begin()) == .denied)
        #expect(next.grant == nil)
      }
    }
  }

  @Test func permissionFollowsBothTheInstanceAndTheGuest() throws {
    try withDefaults { defaults in
      let managed = UUID()
      let access = AccessibilityConsent(managedInstance: managed, defaults: defaults)
      let attempt = access.begin()
      #expect(access.check(first, attempt: attempt) == .ask)
      access.answer(true, attempt: attempt)
      #expect(access.grant == nil)
      #expect(access.ready(attempt: attempt))
      #expect(access.grant == attempt)
      access.invalidate()
      let next = AccessibilityConsent(managedInstance: managed, defaults: defaults)
      let id = next.begin()
      #expect(next.check(first, attempt: id) == .allowed)
      #expect(next.grant == nil)
      #expect(next.ready(attempt: id))
      #expect(next.grant != attempt)
      let other = GuestAccessibilityStatus(
        instance: UUID(), revision: first.revision, revoked: false)
      #expect(next.check(other, attempt: next.begin()) == .ask)
      for scope in [UUID(), nil] {
        let separate = AccessibilityConsent(managedInstance: scope, defaults: defaults)
        #expect(separate.check(first, attempt: separate.begin()) == .ask)
      }
    }
  }

  @Test func recoveredRevocationRequiresAnExplicitChoice() throws {
    try withDefaults { defaults in
      let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      let old = access.begin()
      #expect(access.check(first, attempt: old) == .ask)
      access.answer(true, attempt: old)
      #expect(access.ready(attempt: old))
      access.invalidate()
      let off = GuestAccessibilityStatus(instance: first.instance, revision: UUID(), revoked: true)
      let retry = access.begin()
      #expect(access.check(off, attempt: retry) == .revoked)
      #expect(!access.ready(attempt: retry))
      access.requestPermission()
      let explicit = access.begin()
      #expect(access.check(off, attempt: explicit) == .ask)
      access.answer(true, attempt: explicit)
      access.revoked(attempt: old)
      #expect(access.ready(attempt: explicit))
      access.revoked(attempt: explicit)
      #expect(access.grant == nil)
      let relaunched = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(relaunched.check(first, attempt: relaunched.begin()) == .revoked)
    }
  }

  @Test func aRevocationFlagAlsoBlocksAMatchingSavedRevision() throws {
    try withDefaults { defaults in
      let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      let attempt = access.begin()
      #expect(access.check(first, attempt: attempt) == .ask)
      access.answer(true, attempt: attempt)
      #expect(access.ready(attempt: attempt))
      let off = GuestAccessibilityStatus(
        instance: first.instance, revision: first.revision, revoked: true)
      let retry = access.begin()
      #expect(!access.ready(attempt: retry))
      #expect(access.check(off, attempt: retry) == .revoked)
      #expect(!access.ready(attempt: retry))
      #expect(access.grant == nil)
    }
  }

  @Test func lateStatusPromptAndReadyCannotReopenSharing() throws {
    try withDefaults { defaults in
      let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      let old = access.begin()
      access.invalidate()
      #expect(access.check(first, attempt: old) == nil)
      let current = access.begin()
      #expect(access.check(first, attempt: current) == .ask)
      access.answer(true, attempt: old)
      #expect(!access.ready(attempt: current))
      access.answer(true, attempt: current)
      access.turnOff()
      #expect(!access.ready(attempt: current))
      #expect(access.grant == nil)
      #expect(access.check(first, attempt: access.begin()) == .denied)
    }
  }

  @Test func settingsClickAndAnswerSurviveDifferentTransientFailures() throws {
    try withDefaults { defaults in
      let off = GuestAccessibilityStatus(instance: first.instance, revision: UUID(), revoked: true)
      let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(access.check(off, attempt: access.begin()) == .revoked)
      access.invalidate()
      access.requestPermission()

      // The status socket fails before a prompt can appear.
      let lost = access.begin()
      access.invalidate(retrying: true)
      let prompt = access.begin()
      #expect(access.check(off, attempt: lost) == nil)
      #expect(access.check(off, attempt: prompt) == .ask)
      access.answer(true, attempt: prompt)

      // Android is still closing its previous connection. No second prompt.
      access.invalidate(retrying: true)
      let retry = access.begin()
      #expect(access.check(off, attempt: retry) == .allowed)
      #expect(!access.ready(attempt: prompt))
      #expect(access.grant == nil)

      // The next socket drops after Android accepts the revision but before ready arrives.
      access.invalidate(retrying: true)
      let connected = GuestAccessibilityStatus(
        instance: off.instance, revision: off.revision, revoked: false)
      let last = access.begin()
      #expect(access.check(connected, attempt: last) == .allowed)
      #expect(access.ready(attempt: last))
      #expect(access.grant == last)
      let restarted = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(restarted.check(connected, attempt: restarted.begin()) == .allowed)
      // A successful connection consumes the exception for the revoked flag.
      access.invalidate(retrying: true)
      #expect(access.check(off, attempt: access.begin()) == .revoked)
    }
  }

  @Test func aLiveRevocationNeedsTheReplacementRevisionBeforeAsking() throws {
    try withDefaults { defaults in
      let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      let original = access.begin()
      #expect(access.check(first, attempt: original) == .ask)
      access.answer(true, attempt: original)
      #expect(access.ready(attempt: original))
      access.revoked(attempt: original)
      access.requestPermission()
      let off = GuestAccessibilityStatus(instance: first.instance, revision: UUID(), revoked: true)
      #expect(access.check(off, attempt: access.begin()) == .ask)
    }
  }

  @Test func changedGuestOrRevisionCannotUseAnEarlierClickOrAnswer() throws {
    let off = GuestAccessibilityStatus(
      instance: first.instance, revision: first.revision, revoked: true)
    for changed in [
      GuestAccessibilityStatus(instance: UUID(), revision: off.revision, revoked: false),
      GuestAccessibilityStatus(instance: off.instance, revision: UUID(), revoked: true),
    ] {
      for answered in [false, true] {
        try withDefaults { defaults in
          let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
          #expect(access.check(off, attempt: access.begin()) == .revoked)
          access.requestPermission()
          let attempt = access.begin()
          if answered {
            #expect(access.check(off, attempt: attempt) == .ask)
            access.answer(true, attempt: attempt)
          }
          access.invalidate(retrying: true)
          let next = access.begin()
          let decision = access.check(changed, attempt: next)
          #expect(decision == .denied || decision == .revoked)
          #expect(!access.ready(attempt: next))
          #expect(access.check(off, attempt: access.begin()) == .revoked)
        }
      }
    }
  }

  @Test func cancellationOrRejectionBeforeReadyDoesNotSaveApproval() throws {
    try withDefaults { defaults in
      let off = GuestAccessibilityStatus(
        instance: first.instance, revision: first.revision, revoked: true)
      let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(access.check(off, attempt: access.begin()) == .revoked)
      access.requestPermission()
      access.invalidate()
      #expect(access.check(off, attempt: access.begin()) == .revoked)
      access.requestPermission()
      let prompt = access.begin()
      #expect(access.check(off, attempt: prompt) == .ask)
      access.answer(true, attempt: prompt)
      access.invalidate(retrying: true)
      let retry = access.begin()
      #expect(access.check(off, attempt: retry) == .allowed)
      access.invalidate()
      #expect(!access.ready(attempt: retry))
      #expect(!access.canTurnOff)
      #expect(access.check(first, attempt: access.begin()) == .denied)
      let restarted = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(restarted.check(first, attempt: restarted.begin()) == .denied)
    }
  }

  @Test func withdrawAfterRestartAffectsOnlyTheSelectedManagedInstance() throws {
    try withDefaults { defaults in
      let selected = UUID()
      let other = UUID()
      for instance in [selected, other, nil] {
        let access = AccessibilityConsent(managedInstance: instance, defaults: defaults)
        let attempt = access.begin()
        #expect(access.check(first, attempt: attempt) == .ask)
        access.answer(true, attempt: attempt)
        #expect(access.ready(attempt: attempt))
      }
      let settings = AccessibilityConsent(managedInstance: selected, defaults: defaults)
      #expect(settings.canTurnOff)
      #expect(settings.grant == nil && settings.decision == nil)
      settings.turnOff()
      #expect(!settings.canTurnOff)
      let restarted = AccessibilityConsent(managedInstance: selected, defaults: defaults)
      #expect(restarted.check(first, attempt: restarted.begin()) == .denied)
      for instance in [other, nil] {
        let separate = AccessibilityConsent(managedInstance: instance, defaults: defaults)
        #expect(separate.check(first, attempt: separate.begin()) == .allowed)
      }
    }
  }

  @Test func anInterruptedRevertLeavesSharingOffOnlyForTheSelectedInstance() throws {
    try withDefaults { defaults in
      let managed = UUID()
      let other = UUID()
      for instance in [managed, other, nil] {
        let permission = AccessibilityConsent(managedInstance: instance, defaults: defaults)
        let attempt = permission.begin()
        try #require(permission.check(first, attempt: attempt) == .ask)
        permission.answer(true, attempt: attempt)
        try #require(permission.ready(attempt: attempt))
        permission.invalidate()
      }
      // The process can exit after the engine changes disks and before it returns.
      _ = AccessibilityConsent.suspendForRevert(managed, defaults: defaults)
      let restored = AccessibilityConsent(managedInstance: managed, defaults: defaults)
      #expect(restored.check(first, attempt: restored.begin()) == .denied)
      #expect(!restored.canTurnOff)
      for instance in [other, nil] {
        let separate = AccessibilityConsent(managedInstance: instance, defaults: defaults)
        #expect(separate.check(first, attempt: separate.begin()) == .allowed)
      }
      restored.requestPermission()
      let attempt = restored.begin()
      #expect(restored.check(first, attempt: attempt) == .ask)
      restored.answer(true, attempt: attempt)
      #expect(restored.ready(attempt: attempt))
    }
  }

  @Test func aLateRefusalCannotRestoreWithdrawnPermission() throws {
    try withDefaults { defaults in
      let managed = UUID()
      let permission = AccessibilityConsent(managedInstance: managed, defaults: defaults)
      let attempt = permission.begin()
      try #require(permission.check(first, attempt: attempt) == .ask)
      permission.answer(true, attempt: attempt)
      try #require(permission.ready(attempt: attempt))
      permission.invalidate()
      let restore = AccessibilityConsent.suspendForRevert(managed, defaults: defaults)
      permission.turnOff()
      restore()
      let fresh = AccessibilityConsent(managedInstance: managed, defaults: defaults)
      #expect(fresh.check(first, attempt: fresh.begin()) == .denied)
    }
  }

  @Test func attachedSettingsReadOnlyWhenNeededAndNeverGrantAccess() async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    try await access.inspectAttachedPermission {
      Issue.record("Nothing is saved for an attached guest.")
      return first
    }
    let attempt = access.begin()
    #expect(access.check(first, attempt: attempt) == .ask)
    access.answer(true, attempt: attempt)
    #expect(access.ready(attempt: attempt))
    let other = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)
    let unrelated = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    try await unrelated.inspectAttachedPermission { other }
    #expect(!unrelated.canTurnOff)
    let settings = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    let stale = try await settings.inspectAttachedPermission {
      settings.invalidate()
      return first
    }
    #expect(!stale && !settings.canTurnOff)
    try await settings.inspectAttachedPermission { first }
    #expect(settings.canTurnOff)
    #expect(settings.decision == nil && settings.grant == nil)
    try await settings.inspectAttachedPermission {
      Issue.record("Repeated a completed status lookup.")
      return first
    }
    settings.turnOff()
    let restarted = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    #expect(restarted.check(first, attempt: restarted.begin()) == .denied)
    #expect(restarted.check(other, attempt: restarted.begin()) == .ask)
  }

  @Test func anIdleStatusReplyCannotReplaceAnActiveGuest() async throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    let id = access.begin()
    #expect(access.check(first, attempt: id) == .ask)
    access.answer(true, attempt: id)
    #expect(access.ready(attempt: id))
    access.invalidate()

    let settings = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    let (started, start) = AsyncStream.makeStream(of: Void.self)
    let (replies, reply) = AsyncStream.makeStream(of: Void.self)
    let suspended = Task {
      defer { start.finish() }
      return try await settings.inspectAttachedPermission {
        start.yield()
        var iterator = replies.makeAsyncIterator()
        _ = await iterator.next()
        return first
      }
    }
    var iterator = started.makeAsyncIterator()
    _ = await iterator.next()
    let active = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)
    let attempt = settings.begin()
    #expect(settings.check(active, attempt: attempt) == .ask)
    reply.yield()
    let applied = try await suspended.value
    #expect(!applied)
    #expect(!settings.canTurnOff)
    #expect(settings.decision == .ask && settings.grant == nil)
    settings.answer(false, attempt: attempt)
    #expect(settings.check(first, attempt: settings.begin()) == .allowed)
  }
}
