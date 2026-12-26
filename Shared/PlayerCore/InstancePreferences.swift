import Foundation

/// The preferences kept outside an instance folder. Forget only the removed
/// UUID, including when another instance has the same display name.
package enum InstancePreferences {
  package static let clipboard = "clipboardSyncInstances"
  package static let notifications = "notificationInstances"

  package static func sharing(
    _ key: String, defaults: UserDefaults = .standard, support: URL = PlayerPaths.support
  ) -> SavedRecord<Set<String>> {
    .read(key, defaults: defaults,
          message: "Emulatte couldn’t read your sharing choices. Turn sharing on again if you want to use it.",
          support: support) { raw in
      guard let ids = raw as? [String], ids.allSatisfy({ UUID(uuidString: $0) != nil }) else {
        return nil
      }
      return Set(ids)
    }
  }

  /// Read once so a single change cannot prompt during both lookup and save.
  @discardableResult
  package static func setSharing(
    _ enabled: Bool, for instance: String, key: String, defaults: UserDefaults = .standard,
    support: URL = PlayerPaths.support
  ) -> Bool {
    let previous = sharing(key, defaults: defaults, support: support)
    guard previous.canReplace else { return false }
    var choices = previous.value ?? []
    if enabled { choices.insert(instance) } else { choices.remove(instance) }
    defaults.set(choices.sorted(), forKey: key)
    return true
  }

  @discardableResult
  static func forget(
    _ id: UUID, defaults: UserDefaults, output: OutputPreferences? = nil,
    support: URL = PlayerPaths.support,
    stillPresent: () -> Bool = { true }
  ) throws -> () -> Void {
    for key in [clipboard, notifications] {
      guard let saved = sharing(key, defaults: defaults, support: support).value, saved.contains(id.uuidString) else { continue }
      defaults.set(saved.subtracting([id.uuidString]).sorted(), forKey: key)
    }
    // Leave other instances' choices intact, including keys from newer builds.
    let location = LocationChoiceStore(defaults: defaults, support: support)
    let host = HostStateStore(defaults: defaults, support: support)
    for (key, readable) in [(LocationChoiceStore.key, location.readable), (HostStateStore.key, host.readable)] {
      guard readable else { continue }
      let values = key == LocationChoiceStore.key ? 32_768 : 65_536
      guard let data = defaults.data(forKey: key),
        var saved = try? CheckedJSON(data, bytes: 4 << 20, values: values, maxKeys: 4_096).object(),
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
