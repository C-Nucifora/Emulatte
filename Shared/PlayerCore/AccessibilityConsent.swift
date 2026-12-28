import Foundation

public struct GuestAccessibilityStatus: Decodable, Equatable, Sendable {
  public let instance: UUID
  public let revision: UUID
  public let revoked: Bool?
  /// Service membership can change during startup and is not a permission decision.
  public let enabled: Bool?

  package init(instance: UUID, revision: UUID, revoked: Bool?, enabled: Bool? = nil) {
    self.instance = instance
    self.revision = revision
    self.revoked = revoked
    self.enabled = enabled
  }

  fileprivate var isRevoked: Bool { revoked == true }
}

/// One manager owns the decision. Launchers only see the grant for a live connection.
@MainActor
package final class AccessibilityConsent {
  package enum Decision { case ask, denied, revoked, allowed }

  /// Keep a Settings click and an affirmative answer separate. Neither survives cancellation.
  private enum Pending {
    case requestManaged
    case request(instance: UUID, revision: UUID?)
    case approved(GuestAccessibilityStatus)
  }

  private let defaults: UserDefaults
  private let managedInstance: UUID?
  private var attempt: UUID?
  private var status: GuestAccessibilityStatus?
  private var pending: Pending?
  private var needsRevision = false
  private var inspection: UUID?
  package private(set) var decision: Decision?
  package private(set) var grant: UUID?

  package init(managedInstance: UUID?, defaults: UserDefaults = .standard) {
    self.defaults = defaults
    self.managedInstance = managedInstance
  }

  private func key(_ status: GuestAccessibilityStatus) -> String {
    "accessibilitySharing.\(managedInstance?.uuidString ?? "attached").\(status.instance)"
  }

  struct Choice {
    let key: String
    let managed: UUID?
    let guest: UUID
    let value: String

    var allowed: Bool { UUID(uuidString: value) != nil }
    var suspended: Bool { value.hasPrefix("reverting-") }

    static func preference(_ key: String, defaults: UserDefaults, support: URL = PlayerPaths.support)
      -> SavedRecord<String>
    {
      .read(key, defaults: defaults,
            message: "Emulatte couldn’t read your accessibility choice. Allow access again if you want to use it.",
            support: support) { raw in
        guard let text = raw as? String else { return nil }
        if text == "denied" || text == "revoked" || UUID(uuidString: text) != nil { return text }
        if text.hasPrefix("reverting-"), UUID(uuidString: String(text.dropFirst(10))) != nil { return text }
        return nil
      }
    }

    static func saved(in defaults: UserDefaults) -> [Choice] {
      defaults.dictionaryRepresentation().keys.compactMap { key in
        guard key.hasPrefix("accessibilitySharing.") else { return nil }
        let parts = key.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let guest = UUID(uuidString: String(parts[2])) else { return nil }
        let managed = UUID(uuidString: String(parts[1]))
        guard managed != nil || parts[1] == "attached" else { return nil }
        guard let value = preference(key, defaults: defaults).value else { return nil }
        return Choice(key: key, managed: managed, guest: guest, value: value)
      }
    }

    /// A disk can change guest identity or be opened with Running engine. Use these
    /// links only to keep sharing off. An allowance still needs an exact match.
    static func related(to managed: UUID?, guest: UUID? = nil, in defaults: UserDefaults)
      -> [Choice]
    {
      let all = saved(in: defaults)
      guard let managed else { return all.filter { $0.guest == guest } }
      let local = all.filter { $0.managed == managed }
      let known = Set(local.map(\.guest))
      return local
        + all.filter { $0.managed == nil && ($0.guest == guest || known.contains($0.guest)) }
    }

    func withdraw(in defaults: UserDefaults, as reason: String) {
      if allowed || suspended { defaults.set(reason, forKey: key) }
    }
  }

  /// Preserve decisions for surviving disks, including linked withdrawals
  /// when the same guest was also opened through Running Engine.
  nonisolated static func retainedKeys(for instances: Set<UUID>, defaults: UserDefaults) -> Set<String> {
    let choices = Choice.saved(in: defaults)
    let local = choices.filter { choice in
      choice.managed.map(instances.contains) == true
    }
    let guests = Set(local.map(\.guest))
    let linked = choices.filter { $0.managed == nil && guests.contains($0.guest) }
    return Set((local + linked).map(\.key))
  }

  /// A guest may also have been opened through Running Engine. Leave an
  /// attached choice alone if another managed disk shares that guest identity.
  nonisolated static func forget(managedInstance id: UUID, defaults: UserDefaults) -> () -> Void {
    let others = Set(Choice.saved(in: defaults).filter { $0.managed != nil && $0.managed != id }.map(\.guest))
    let removed = Choice.related(to: id, in: defaults).filter {
      $0.managed == id || !others.contains($0.guest)
    }
    for choice in removed { defaults.removeObject(forKey: choice.key) }
    return {
      // A newer decision always wins, including a withdrawal during removal.
      for choice in removed where defaults.object(forKey: choice.key) == nil {
        defaults.set(choice.value, forKey: choice.key)
      }
    }
  }

  /// Withdraw stored allowances for one managed instance. Stop any live session separately.
  nonisolated package static func withdraw(managedInstance: UUID, defaults: UserDefaults = .standard) {
    for choice in Choice.related(to: managedInstance, in: defaults) {
      choice.withdraw(in: defaults, as: "denied")
    }
  }

  /// The previous disk can still hold a revision that Android has since revoked.
  /// Save no grant on disk during the revert. Only a confirmed refusal can undo this.
  nonisolated static func suspendForRevert(
    _ instance: UUID, defaults: UserDefaults = .standard
  ) -> () -> Void {
    let marker = "reverting-\(UUID().uuidString)"
    let previous = Choice.related(to: instance, in: defaults).filter(\.allowed)
    for choice in previous { defaults.set(marker, forKey: choice.key) }
    return {
      for choice in previous where defaults.string(forKey: choice.key) == marker {
        defaults.set(choice.value, forKey: choice.key)
      }
    }
  }

  /// Settings can withdraw permission without ever authorizing a connection.
  package var canTurnOff: Bool {
    if case .approved = pending { return true }
    guard managedInstance != nil || status != nil else { return false }
    return Choice.related(to: managedInstance, guest: status?.instance, in: defaults)
      .contains(where: \.allowed)
  }

  /// Check a saved choice without starting a connection or recording a prompt.
  /// An attached runtime needs a guest lookup to identify which choice applies.
  @discardableResult
  package func inspectPermission(
    read: @MainActor () async throws -> GuestAccessibilityStatus
  ) async throws -> Bool {
    guard status == nil, attempt == nil, !Task.isCancelled else { return false }
    if let managedInstance {
      guard !Choice.related(to: managedInstance, in: defaults).isEmpty else { return false }
    } else if Choice.saved(in: defaults).isEmpty {
      return false
    }
    let token = UUID()
    inspection = token
    defer { if inspection == token { inspection = nil } }
    do {
      let current = try await read()
      guard inspection == token, !Task.isCancelled else { return false }
      status = current
      let choices = reconcile(current)
      let preference = Choice.preference(key(current), defaults: defaults)
      guard preference.canReplace else { decision = .denied; return false }
      let saved = preference.value
      if current.isRevoked || saved == "revoked" {
        defaults.set("revoked", forKey: key(current))
        decision = .revoked
      } else if saved != current.revision.uuidString && !choices.isEmpty {
        decision = .denied
      }
      return true
    } catch {
      guard inspection == token, !Task.isCancelled else { return false }
      throw error
    }
  }

  /// A new connection, including a retry on the same socket path, needs a new grant.
  package func begin() -> UUID {
    inspection = nil
    let next = UUID()
    attempt = next
    decision = nil
    grant = nil
    return next
  }

  package func invalidate(retrying: Bool = false) {
    inspection = nil
    attempt = nil
    grant = nil
    if !retrying {
      if pending != nil || decision == .ask { decision = .denied }
      pending = nil
    }
  }

  package func requestPermission() {
    guard decision == .denied || decision == .revoked else { return }
    guard let status else {
      // Settings can withdraw a managed choice before the first status succeeds.
      // A later click may ask about this instance, never grant it directly.
      if managedInstance != nil { pending = .requestManaged }
      return
    }
    // A live revocation event identifies the guest but omits its replacement revision.
    pending = .request(instance: status.instance, revision: needsRevision ? nil : status.revision)
  }

  /// The socket can close before the revocation event arrives. Check the revision
  /// even when Settings only wants to know whether it can offer Stop Sharing.
  private func reconcile(_ status: GuestAccessibilityStatus) -> [Choice] {
    let choices = Choice.related(to: managedInstance, guest: status.instance, in: defaults)
    // Two managed disks can share a guest UUID. If this attached revision matches
    // one of them, it says nothing about the revision stored on the other disk.
    let matchesManagedDisk =
      managedInstance == nil
      && choices.contains {
        $0.managed != nil && $0.value == status.revision.uuidString
      }
    for choice in choices {
      let stale =
        choice.allowed && choice.guest == status.instance
        && choice.value != status.revision.uuidString
        && !(matchesManagedDisk && choice.managed != nil)
      if status.isRevoked || stale {
        choice.withdraw(in: defaults, as: "revoked")
      }
    }
    return choices
  }

  private func preferences(for status: GuestAccessibilityStatus, key: String) -> ([Choice], SavedRecord<String>) {
    func read() -> ([Choice], SavedRecord<String>) {
      (reconcile(status), Choice.preference(key, defaults: defaults))
    }
    if pending != nil { return RecoveredSettings.withUserAction(read) }
    return read()
  }

  package func check(_ status: GuestAccessibilityStatus, attempt: UUID) -> Decision? {
    guard attempt == self.attempt else { return nil }
    self.status = status
    needsRevision = false
    let key = key(status)
    let (choices, preference) = preferences(for: status, key: key)
    guard preference.canReplace else {
      pending = nil
      decision = .denied
      return decision
    }
    let saved = preference.value
    switch pending {
    case .requestManaged:
      pending = nil
    case .request(let instance, let revision):
      pending = nil
      guard instance == status.instance, revision == nil || revision == status.revision else {
        decision = .denied
        return decision
      }
    case .approved(let previous):
      if previous.instance == status.instance, previous.revision == status.revision,
        previous.isRevoked || !status.isRevoked
      {
        pending = .approved(status)
        decision = .allowed
      } else {
        pending = nil
        decision = status.isRevoked ? .revoked : .denied
      }
      return decision
    case nil:
      if !status.isRevoked, saved == status.revision.uuidString {
        decision = .allowed
        return decision
      }
      if status.isRevoked || saved == "revoked" {
        defaults.set("revoked", forKey: key)
        decision = .revoked
        return decision
      }
      if !choices.isEmpty || defaults.object(forKey: key) != nil {
        // An attached lookup of a managed guest is not a decision for its clones.
        if saved == nil && managedInstance != nil { defaults.set("denied", forKey: key) }
        decision = .denied
        return decision
      }
    }

    // Closing the prompt, quitting or pausing must not cause another automatic prompt.
    defaults.set("denied", forKey: key)
    decision = .ask
    return decision
  }

  package func answer(_ allow: Bool, attempt: UUID) {
    guard self.attempt == attempt, decision == .ask, let status else { return }
    pending = allow ? .approved(status) : nil
    decision = allow ? .allowed : .denied
  }

  package func turnOff() {
    RecoveredSettings.withUserAction { withdrawSharing() }
  }

  private func withdrawSharing() {
    for choice in Choice.related(to: managedInstance, guest: status?.instance, in: defaults) {
      choice.withdraw(in: defaults, as: "denied")
    }
    if let status, Choice.preference(key(status), defaults: defaults).canReplace {
      defaults.set("denied", forKey: key(status))
    }
    decision = .denied
    invalidate()
  }

  package func revoked(attempt: UUID) {
    guard self.attempt == attempt, let status else { return }
    invalidate()
    for choice in Choice.related(to: managedInstance, guest: status.instance, in: defaults) {
      choice.withdraw(in: defaults, as: "revoked")
    }
    if Choice.preference(key(status), defaults: defaults).canReplace {
      defaults.set("revoked", forKey: key(status))
    }
    needsRevision = true
    decision = .revoked
  }

  package func ready(attempt: UUID) -> Bool {
    guard attempt == self.attempt, decision == .allowed, let status else { return false }
    let current = Choice.preference(key(status), defaults: defaults)
    guard current.canReplace else { return false }
    if case .approved = pending {
      defaults.set(status.revision.uuidString, forKey: key(status))
      pending = nil
    } else if current.value != status.revision.uuidString { return false }
    grant = attempt
    return true
  }
}
