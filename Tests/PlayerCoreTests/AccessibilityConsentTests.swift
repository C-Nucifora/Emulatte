import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@MainActor
@Suite("Android accessibility consent")
struct AccessibilityConsentTests {
  private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let name = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    try body(defaults)
  }

  private let first = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)

  @Test func damagedConsentIsPreservedWithoutGrantingAccess() throws {
    try withDefaults { defaults in
      let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let key = "accessibilitySharing.attached.\(first.instance)"
      defaults.set("invalid", forKey: key)
      let saved = AccessibilityConsent.Choice.preference(key, defaults: defaults, support: root)
      #expect(saved.value == nil)
      #expect(saved.canReplace)
      let directory = root.appending(path: "Recovered Settings")
      let copies = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      #expect(copies.count == 1)
    }
  }

  @Test func olderStatusRepliesCanOmitEitherSwitchField() throws {
    let identity = #""instance":"\#(first.instance)","revision":"\#(first.revision)""#
    func decode(_ flags: String) throws -> GuestAccessibilityStatus {
      try JSONDecoder().decode(GuestAccessibilityStatus.self, from: Data("{\(identity)\(flags)}".utf8))
    }
    let old = try decode("")
    #expect(old.enabled == nil && old.revoked == nil)
    #expect(try decode(#","revoked":false"#) == first)
    let current = try decode(#","enabled":true,"revoked":true"#)
    #expect(current.enabled == true && current.revoked == true)
    try withDefaults { defaults in
      let consent = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      let attempt = consent.begin()
      #expect(consent.check(old, attempt: attempt) == .ask)
      consent.answer(true, attempt: attempt)
      #expect(consent.ready(attempt: attempt))
      #expect(consent.check(first, attempt: consent.begin()) == .allowed)
      #expect(consent.check(current, attempt: consent.begin()) == .revoked)
    }
  }

  @Test(arguments: [true, false])
  func theAndroidSwitchAloneCannotGrantOrWithdrawPermission(enabled: Bool) throws {
    try withDefaults { defaults in
      let idle = GuestAccessibilityStatus(
        instance: first.instance, revision: first.revision, revoked: false, enabled: false)
      let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      let attempt = access.begin()
      #expect(access.check(idle, attempt: attempt) == .ask)
      access.answer(true, attempt: attempt)
      #expect(access.ready(attempt: attempt))

      let next = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(next.check(idle, attempt: next.begin()) == .allowed)
      let off = GuestAccessibilityStatus(
        instance: first.instance, revision: UUID(), revoked: true, enabled: enabled)
      #expect(next.check(off, attempt: next.begin()) == .revoked)
      #expect(!next.canTurnOff)
      let restarted = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(restarted.check(idle, attempt: restarted.begin()) == .revoked)
      #expect(restarted.check(off, attempt: restarted.begin()) == .revoked)
      restarted.requestPermission()
      let fresh = restarted.begin()
      #expect(restarted.check(off, attempt: fresh) == .ask)
      restarted.answer(true, attempt: fresh)
      #expect(restarted.ready(attempt: fresh))
      let key = "accessibilitySharing.attached.\(first.instance)"
      #expect(defaults.string(forKey: key) == off.revision.uuidString)
    }
  }

  @Test func forgettingOneInstanceLeavesTheOtherOwnersChoices() throws {
    try withDefaults { defaults in
      let id = UUID(), other = UUID(), shared = UUID(), local = UUID()
      let retained = ["accessibilitySharing.\(other).\(shared)", "accessibilitySharing.attached.\(shared)"]
      let removed = [
        "accessibilitySharing.\(id).\(shared)", "accessibilitySharing.\(id).\(local)",
        "accessibilitySharing.attached.\(local)",
      ]
      let arrays = [InstancePreferences.clipboard, InstancePreferences.notifications]
      for key in arrays { defaults.set([id.uuidString, other.uuidString], forKey: key) }
      for key in retained + removed { defaults.set(first.revision.uuidString, forKey: key) }
      let stores = [LocationChoiceStore.key, HostStateStore.key]
      for key in stores {
        var choice: [String: Any] = key == LocationChoiceStore.key
          ? ["mode": "off"] : ["off": [], "resume": []]
        choice["future"] = true
        let saved = [id.uuidString: choice, other.uuidString: choice]
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: key)
      }
      try InstancePreferences.forget(id, defaults: defaults)
      for key in arrays { #expect(defaults.stringArray(forKey: key) == [other.uuidString]) }
      for key in removed { #expect(defaults.object(forKey: key) == nil) }
      for key in retained { #expect(defaults.string(forKey: key) == first.revision.uuidString) }
      for key in stores {
        let data = try #require(defaults.data(forKey: key))
        let result = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        #expect(result.count == 1)
        #expect(result[other.uuidString]?["future"] as? Bool == true)
      }
    }
  }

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
      #expect(next.check(other, attempt: next.begin()) == .denied)
      let separate = AccessibilityConsent(managedInstance: UUID(), defaults: defaults)
      #expect(separate.check(first, attempt: separate.begin()) == .ask)
      let attached = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(attached.check(first, attempt: attached.begin()) == .denied)
    }
  }

  @Test func anAttachedCheckDoesNotAnswerForANewManagedClone() throws {
    try withDefaults { defaults in
      let managed = AccessibilityConsent(managedInstance: UUID(), defaults: defaults)
      let attempt = managed.begin()
      try #require(managed.check(first, attempt: attempt) == .ask)
      managed.answer(true, attempt: attempt)
      try #require(managed.ready(attempt: attempt))
      managed.invalidate()

      let attached = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(attached.check(first, attempt: attached.begin()) == .denied)
      #expect(attached.check(first, attempt: attached.begin()) == .denied)
      let clone = AccessibilityConsent(managedInstance: UUID(), defaults: defaults)
      #expect(clone.check(first, attempt: clone.begin()) == .ask)
    }
  }

  @Test(arguments: [true, false])
  func attachingToOneManagedClonePreservesTheOther(idle: Bool) async throws {
    let name = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let a = UUID()
    let b = UUID()
    let second = GuestAccessibilityStatus(
      instance: first.instance, revision: UUID(), revoked: false)
    for (id, guest) in [(a, first), (b, second)] {
      let managed = AccessibilityConsent(managedInstance: id, defaults: defaults)
      let attempt = managed.begin()
      try #require(managed.check(guest, attempt: attempt) == .ask)
      managed.answer(true, attempt: attempt)
      try #require(managed.ready(attempt: attempt))
      managed.invalidate()
    }

    let attached = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    if idle {
      let inspected = try await attached.inspectPermission { first }
      #expect(inspected)
    } else {
      #expect(attached.check(first, attempt: attached.begin()) == .denied)
    }
    #expect(attached.grant == nil)
    for (id, guest) in [(a, first), (b, second)] {
      let managed = AccessibilityConsent(managedInstance: id, defaults: defaults)
      #expect(managed.check(guest, attempt: managed.begin()) == .allowed)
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
        if instance == nil {
          #expect(access.check(first, attempt: access.begin()) == .denied)
          access.requestPermission()
        }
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
      let separate = AccessibilityConsent(managedInstance: other, defaults: defaults)
      #expect(separate.check(first, attempt: separate.begin()) == .allowed)
      let attached = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(attached.check(first, attempt: attached.begin()) == .denied)
    }
  }

  @Test func anInterruptedRevertLeavesSharingOffOnlyForTheSelectedInstance() throws {
    try withDefaults { defaults in
      let managed = UUID()
      let other = UUID()
      for instance in [managed, other, nil] {
        let permission = AccessibilityConsent(managedInstance: instance, defaults: defaults)
        if instance == nil {
          try #require(permission.check(first, attempt: permission.begin()) == .denied)
          permission.requestPermission()
        }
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
      let separate = AccessibilityConsent(managedInstance: other, defaults: defaults)
      #expect(separate.check(first, attempt: separate.begin()) == .allowed)
      let attached = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      #expect(attached.check(first, attempt: attached.begin()) == .denied)
      restored.requestPermission()
      let attempt = restored.begin()
      #expect(restored.check(first, attempt: attempt) == .ask)
      restored.answer(true, attempt: attempt)
      #expect(restored.ready(attempt: attempt))
    }
  }

  @Test(arguments: ["refused", "allowed", "revoked"])
  func goingBackToAReleaseWithoutGuestIdentityDoesNotAskAgain(_ choice: String) throws {
    try withDefaults { defaults in
      let id = UUID()
      let pending = AccessibilityConsent(managedInstance: id, defaults: defaults)
      let attempt = pending.begin()
      try #require(pending.check(first, attempt: attempt) == .ask)
      pending.answer(choice != "refused", attempt: attempt)
      if choice != "refused" { try #require(pending.ready(attempt: attempt)) }
      if choice == "revoked" { pending.revoked(attempt: attempt) }
      pending.invalidate()

      // The old disk predates a11y.status. Installing the update again creates another UUID.
      _ = AccessibilityConsent.suspendForRevert(id, defaults: defaults)
      let fresh = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)
      let next = AccessibilityConsent(managedInstance: id, defaults: defaults)
      let check = next.begin()
      let decision = next.check(fresh, attempt: check)
      try #require(decision == .denied || decision == .revoked)
      #expect(!next.ready(attempt: check))
      next.invalidate()
      next.requestPermission()
      #expect(next.check(fresh, attempt: next.begin()) == .ask)
    }
  }

  @Test(arguments: [true, false])
  func stopSharingCoversEarlierGuestsOfTheSameManagedInstance(live: Bool) throws {
    try withDefaults { defaults in
      let id = UUID()
      let replacement = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)
      // Both identities already have saved approvals under this folder.
      for guest in [first, replacement] {
        defaults.set(
          guest.revision.uuidString, forKey: "accessibilitySharing.\(id).\(guest.instance)")
      }
      if live {
        let access = AccessibilityConsent(managedInstance: id, defaults: defaults)
        let attempt = access.begin()
        try #require(access.check(replacement, attempt: attempt) == .allowed)
        try #require(access.ready(attempt: attempt))
        access.turnOff()
      } else {
        AccessibilityConsent.withdraw(managedInstance: id, defaults: defaults)
      }
      let restored = AccessibilityConsent(managedInstance: id, defaults: defaults)
      #expect(!restored.canTurnOff)
      #expect(restored.check(first, attempt: restored.begin()) == .denied)
    }
  }

  @Test(arguments: [true, false])
  func androidWithdrawalSurvivesGoingBackAndReattaching(live: Bool) throws {
    try withDefaults { defaults in
      let id = UUID()
      // An earlier connection to this same guest through Running engine was approved.
      defaults.set(
        first.revision.uuidString, forKey: "accessibilitySharing.attached.\(first.instance)")
      defaults.set(
        first.revision.uuidString, forKey: "accessibilitySharing.\(id).\(first.instance)")
      let managed = AccessibilityConsent(managedInstance: id, defaults: defaults)
      let session = managed.begin()
      try #require(managed.check(first, attempt: session) == .allowed)
      try #require(managed.ready(attempt: session))
      if live {
        managed.revoked(attempt: session)
      } else {
        managed.invalidate()
        let off = GuestAccessibilityStatus(
          instance: first.instance, revision: UUID(), revoked: true)
        try #require(managed.check(off, attempt: managed.begin()) == .revoked)
      }
      managed.invalidate()
      _ = AccessibilityConsent.suspendForRevert(id, defaults: defaults)
      let attached = AccessibilityConsent(managedInstance: nil, defaults: defaults)
      let attempt = attached.begin()
      let decision = attached.check(first, attempt: attempt)
      #expect(decision == .denied || decision == .revoked)
      #expect(!attached.ready(attempt: attempt))
    }
  }

  @Test(arguments: [true, false])
  func switchingEnginesDoesNotRepeatThePromptOrUndoStopSharing(startManaged: Bool) throws {
    try withDefaults { defaults in
      let id = UUID()
      let from: UUID? = startManaged ? id : nil
      let to: UUID? = startManaged ? nil : id
      let saved = AccessibilityConsent(managedInstance: from, defaults: defaults)
      let attempt = saved.begin()
      try #require(saved.check(first, attempt: attempt) == .ask)
      saved.answer(true, attempt: attempt)
      try #require(saved.ready(attempt: attempt))
      saved.invalidate()

      let current = AccessibilityConsent(managedInstance: to, defaults: defaults)
      let next = current.begin()
      #expect(current.check(first, attempt: next) == .denied)
      #expect(current.canTurnOff)
      #expect(!current.ready(attempt: next))
      current.invalidate()
      current.requestPermission()
      let explicit = current.begin()
      try #require(current.check(first, attempt: explicit) == .ask)
      current.answer(true, attempt: explicit)
      try #require(current.ready(attempt: explicit))
      current.turnOff()

      let back = AccessibilityConsent(managedInstance: from, defaults: defaults)
      #expect(back.check(first, attempt: back.begin()) == .denied)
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

  @Test(arguments: [true, false])
  func idleInspectionInvalidatesWithdrawnOrObsoleteGrants(revoked: Bool) async throws {
    let name = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let id = UUID()
    let saved = "accessibilitySharing.\(id).\(first.instance)"
    defaults.set(first.revision.uuidString, forKey: saved)
    let settings = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    settings.turnOff()
    #expect(defaults.string(forKey: saved) == first.revision.uuidString)
    let current = GuestAccessibilityStatus(
      instance: first.instance, revision: revoked ? first.revision : UUID(), revoked: revoked)
    let inspected = try await settings.inspectPermission { current }
    #expect(inspected)
    #expect(!settings.canTurnOff && settings.grant == nil)
    let managed = AccessibilityConsent(managedInstance: id, defaults: defaults)
    #expect(managed.check(first, attempt: managed.begin()) == .revoked)
  }

  @Test func aStoppedWithdrawalCannotBeUndoneByALateRefusal() throws {
    try withDefaults { defaults in
      let id = UUID()
      let local = "accessibilitySharing.\(id).\(first.instance)"
      let attached = "accessibilitySharing.attached.\(first.instance)"
      let unrelated = "accessibilitySharing.attached.\(UUID())"
      let malformed = "accessibilitySharing.\(id).\(first.instance).extra"
      for key in [local, attached, unrelated, malformed] {
        defaults.set(first.revision.uuidString, forKey: key)
      }
      let restore = AccessibilityConsent.suspendForRevert(id, defaults: defaults)
      AccessibilityConsent.withdraw(managedInstance: id, defaults: defaults)
      restore()
      #expect(defaults.string(forKey: local) == "denied")
      #expect(defaults.string(forKey: attached) == "denied")
      #expect(defaults.string(forKey: unrelated) == first.revision.uuidString)
      #expect(defaults.string(forKey: malformed) == first.revision.uuidString)
    }
  }

  @Test(arguments: [true, false])
  func settingsRecoverAnAndroidWithdrawalWithoutPrompting(managed: Bool) async throws {
    let name = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let id = managed ? UUID() : nil
    let access = AccessibilityConsent(managedInstance: id, defaults: defaults)
    let attempt = access.begin()
    #expect(access.check(first, attempt: attempt) == .ask)
    access.answer(true, attempt: attempt)
    #expect(access.ready(attempt: attempt))
    let settings = AccessibilityConsent(managedInstance: id, defaults: defaults)
    let off = GuestAccessibilityStatus(
      instance: first.instance, revision: UUID(), revoked: true, enabled: false)
    try await settings.inspectPermission { off }
    #expect(!settings.canTurnOff && settings.grant == nil && settings.decision == .revoked)
    let restarted = AccessibilityConsent(managedInstance: id, defaults: defaults)
    try await restarted.inspectPermission { first }
    #expect(!restarted.canTurnOff && restarted.decision == .revoked)
    #expect(restarted.check(first, attempt: restarted.begin()) == .revoked)
  }

  @Test func attachedSettingsReadOnlyWhenNeededAndNeverGrantAccess() async throws {
    let name = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let access = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    try await access.inspectPermission {
      Issue.record("Nothing is saved for an attached guest.")
      return first
    }
    let attempt = access.begin()
    #expect(access.check(first, attempt: attempt) == .ask)
    access.answer(true, attempt: attempt)
    #expect(access.ready(attempt: attempt))
    let other = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)
    let unrelated = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    try await unrelated.inspectPermission { other }
    #expect(!unrelated.canTurnOff)
    let settings = AccessibilityConsent(managedInstance: nil, defaults: defaults)
    let stale = try await settings.inspectPermission {
      settings.invalidate()
      return first
    }
    #expect(!stale && !settings.canTurnOff)
    try await settings.inspectPermission { first }
    #expect(settings.canTurnOff)
    #expect(settings.decision == nil && settings.grant == nil)
    try await settings.inspectPermission {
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
    let defaults = try #require(testDefaults(suiteName: name))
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
      return try await settings.inspectPermission {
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
