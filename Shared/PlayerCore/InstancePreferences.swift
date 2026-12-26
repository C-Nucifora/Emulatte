import Foundation

/// The preferences kept outside an instance folder. Forget only the removed
/// UUID, including when another instance has the same display name.
package enum InstancePreferences {
  package static let clipboard = "clipboardSyncInstances"
  package static let notifications = "notificationInstances"

  @MainActor
  package static func forget(_ id: UUID, defaults: UserDefaults = .standard) {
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
    AccessibilityConsent.forget(managedInstance: id, defaults: defaults)
  }
}
