/// Remembers which apps each Android instance has listed, to tell an app that
/// was uninstalled from one that belongs to another instance.
///
/// Android leaves an app out of its list for a moment while it updates it, so
/// one list is never enough. Ask again before removing anything.
public struct LauncherLedger: Codable, Equatable, Sendable {
  private var apps: [String: Set<String>] = [:]

  public init() {}

  /// Records a list from `instance`. Returns the apps that this instance used to
  /// list, and that no other instance has. They stay on record until `forget`.
  public mutating func update(_ listed: Set<String>, instance: String) -> Set<String> {
    let gone = apps[instance, default: []].subtracting(listed)
    apps[instance] = listed.union(gone)
    return apps.reduce(gone) { $1.key == instance ? $0 : $0.subtracting($1.value) }
  }

  /// Records a list from an external engine. It could be a different Android
  /// each time, so a missing app says nothing.
  public mutating func replace(_ listed: Set<String>, instance: String) {
    apps[instance] = listed
  }

  public mutating func forget(_ removed: Set<String>, instance: String) {
    apps[instance]?.subtract(removed)
  }

  /// Hands the apps of deleted instances to `heir`, whose next list settles
  /// whether they still exist.
  public mutating func retire(into heir: String, where isDeleted: (String) -> Bool) {
    for (instance, listed) in apps where instance != heir && isDeleted(instance) {
      apps[heir, default: []].formUnion(listed)
      apps[instance] = nil
    }
  }
}
