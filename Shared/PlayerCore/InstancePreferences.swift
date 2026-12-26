import Foundation

/// The preferences kept outside an instance folder. Forget only the removed
/// UUID, including when another instance has the same display name.
package enum InstancePreferences {
  package static let clipboard = "clipboardSyncInstances"
  package static let notifications = "notificationInstances"

  @discardableResult
  static func forget(
    _ id: UUID, defaults: UserDefaults, output: OutputPreferences? = nil,
    stillPresent: () -> Bool = { true }
  ) throws -> () -> Void {
    for key in [clipboard, notifications] {
      guard let saved = defaults.stringArray(forKey: key), saved.contains(id.uuidString) else { continue }
      defaults.set(saved.filter { $0 != id.uuidString }, forKey: key)
    }
    // Leave other instances' choices intact, including keys from newer builds.
    for key in [LocationChoiceStore.key, HostStateStore.key] {
      guard let data = defaults.data(forKey: key),
        var saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        saved.removeValue(forKey: id.uuidString) != nil,
        let remaining = try? JSONSerialization.data(withJSONObject: saved)
      else { continue }
      defaults.set(remaining, forKey: key)
    }
    (output ?? OutputPreferences(defaults: defaults)).forget(id)
    let restoreAccessibility = AccessibilityConsent.forget(managedInstance: id, defaults: defaults)
    // Finish writing the choices before the folder can be put back from the
    // Trash, even if the manager exits immediately after the move.
    guard defaults.synchronize() else {
      if stillPresent() { restoreAccessibility() }
      throw PlayerError(
        "Emulatte couldn’t save the changes to sound and sharing. The instance is still in place. Check its sound and sharing settings before starting Android.")
    }
    return restoreAccessibility
  }
}
