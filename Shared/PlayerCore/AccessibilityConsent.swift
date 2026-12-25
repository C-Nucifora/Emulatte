import Foundation

public struct GuestAccessibilityStatus: Decodable, Equatable, Sendable {
  public let instance: UUID
  public let revision: UUID
  public let revoked: Bool
}

/// One manager owns the decision. Launchers only see the grant for a live connection.
@MainActor
package final class AccessibilityConsent {
  package enum Decision { case ask, denied, revoked, allowed }

  /// Keep a Settings click and an affirmative answer separate. Neither survives cancellation.
  private enum Pending {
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

  private nonisolated static func prefix(_ instance: UUID?) -> String {
    "accessibilitySharing.\(instance?.uuidString ?? "attached")."
  }

  private func key(_ status: GuestAccessibilityStatus) -> String {
    Self.prefix(managedInstance) + status.instance.uuidString
  }

  private nonisolated static func allowances(
    _ instance: UUID?, in defaults: UserDefaults
  ) -> [(key: String, revision: String)] {
    let prefix = prefix(instance)
    return defaults.dictionaryRepresentation().compactMap { key, value in
      guard key.hasPrefix(prefix), UUID(uuidString: String(key.dropFirst(prefix.count))) != nil,
        let saved = value as? String, UUID(uuidString: saved) != nil
      else { return nil }
      return (key, saved)
    }
  }

  /// Withdraw stored allowances for one managed instance. Stop any live session separately.
  package static func withdraw(managedInstance: UUID, defaults: UserDefaults = .standard) {
    for (key, _) in allowances(managedInstance, in: defaults) {
      defaults.set("denied", forKey: key)
    }
  }

  /// The previous disk can still hold a revision that Android has since revoked.
  /// Save no grant on disk during the revert. Only a confirmed refusal can undo this.
  nonisolated static func suspendForRevert(
    _ instance: UUID, defaults: UserDefaults = .standard
  ) -> () -> Void {
    let marker = "reverting-\(UUID().uuidString)"
    let previous = allowances(instance, in: defaults)
    for (key, _) in previous { defaults.set(marker, forKey: key) }
    return {
      for (key, saved) in previous where defaults.string(forKey: key) == marker {
        defaults.set(saved, forKey: key)
      }
    }
  }

  /// Settings can withdraw permission without ever authorizing a connection.
  package var canTurnOff: Bool {
    if case .approved = pending { return true }
    if let status {
      return defaults.string(forKey: key(status)).flatMap(UUID.init(uuidString:)) != nil
    }
    guard let managedInstance else { return false }
    return !Self.allowances(managedInstance, in: defaults).isEmpty
  }

  /// An attached runtime has no managed UUID. Only Settings needs this lookup while idle.
  @discardableResult
  package func inspectAttachedPermission(
    read: @MainActor () async throws -> GuestAccessibilityStatus
  ) async throws -> Bool {
    guard managedInstance == nil, status == nil, attempt == nil, !Task.isCancelled,
      !Self.allowances(nil, in: defaults).isEmpty
    else { return false }
    let token = UUID()
    inspection = token
    defer { if inspection == token { inspection = nil } }
    do {
      let current = try await read()
      guard inspection == token, !Task.isCancelled else { return false }
      status = current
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
    guard let status, decision == .denied || decision == .revoked else { return }
    // A live revocation event identifies the guest but omits its replacement revision.
    pending = .request(instance: status.instance, revision: needsRevision ? nil : status.revision)
  }

  package func check(_ status: GuestAccessibilityStatus, attempt: UUID) -> Decision? {
    guard attempt == self.attempt else { return nil }
    self.status = status
    needsRevision = false
    let key = key(status)
    let saved = defaults.string(forKey: key)
    switch pending {
    case .request(let instance, let revision):
      pending = nil
      guard instance == status.instance, revision == nil || revision == status.revision else {
        decision = .denied
        return decision
      }
    case .approved(let previous):
      if previous.instance == status.instance, previous.revision == status.revision,
        previous.revoked || !status.revoked
      {
        pending = .approved(status)
        decision = .allowed
      } else {
        pending = nil
        decision = status.revoked ? .revoked : .denied
      }
      return decision
    case nil:
      if !status.revoked, saved == status.revision.uuidString {
        decision = .allowed
        return decision
      }
      if status.revoked || saved == "revoked" || saved.flatMap(UUID.init(uuidString:)) != nil {
        // A lost revocation event still invalidates every previously saved revision.
        defaults.set("revoked", forKey: key)
        decision = .revoked
        return decision
      }
      if defaults.object(forKey: key) != nil {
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
    if let status {
      defaults.set("denied", forKey: key(status))
    } else if let managedInstance {
      Self.withdraw(managedInstance: managedInstance, defaults: defaults)
    }
    decision = .denied
    invalidate()
  }

  package func revoked(attempt: UUID) {
    guard self.attempt == attempt, let status else { return }
    invalidate()
    defaults.set("revoked", forKey: key(status))
    needsRevision = true
    decision = .revoked
  }

  package func ready(attempt: UUID) -> Bool {
    guard attempt == self.attempt, decision == .allowed, let status else { return false }
    if case .approved = pending {
      defaults.set(status.revision.uuidString, forKey: key(status))
      pending = nil
    }
    grant = attempt
    return true
  }
}
