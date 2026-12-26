/// Remembers which apps each Android instance has listed, to tell an app that
/// was uninstalled from one that belongs to another instance.
///
/// Android leaves an app out of its list for a moment while it updates it, so
/// one list is never enough. Ask again before removing anything.
public struct LauncherLedger: Codable, Equatable, Sendable {
  private static let attached = "attached"
  private var apps: [String: Set<String>] = [:]

  private var rebuilding: Bool?
  public var needsInventory: Bool { rebuilding == true }

  public init(rebuilding: Bool = false) {
    self.rebuilding = rebuilding ? true : nil
  }

  public var listedOwners: Set<String> { Set(apps.keys) }

  /// Only development builds offer a connection to an external engine.
  public mutating func finishRecovery(managed: Set<String>, requiresAttached: Bool) {
    guard needsInventory, !requiresAttached || apps[Self.attached] != nil,
      managed.isSubset(of: apps.keys) else { return }
    rebuilding = nil
  }

  public enum Step: Equatable, Sendable {
    case done
    case recheck(Set<String>)
    case remove(Set<String>, instance: String)
  }

  /// Record every list, even if the work to make its launchers never starts.
  /// The follow-up can confirm an absence but cannot request another list.
  public mutating func record(
    _ listed: Set<String>, instance: String?, confirming missing: Set<String>? = nil,
    isDeleted: (String) -> Bool
  ) -> Step {
    if needsInventory {
      // Keep claims made since recovery even if an app disappears while
      // another instance still owes us its first list.
      if let instance {
        apps[instance, default: []].formUnion(listed)
      } else {
        replaceAttached(listed)
      }
      return .done
    }
    guard let instance else {
      replaceAttached(listed)
      return .done
    }
    retire(into: instance, where: isDeleted)
    let absent = update(listed, instance: instance)
    guard let missing else { return absent.isEmpty ? .done : .recheck(absent) }
    let confirmed = absent.intersection(missing)
    return confirmed.isEmpty ? .done : .remove(confirmed, instance: instance)
  }

  /// Returns the apps to check again in this instance. Even a shared app needs
  /// a second check, or two instances can keep claiming it after both uninstall it.
  public mutating func update(_ listed: Set<String>, instance: String) -> Set<String> {
    let gone = apps[instance, default: []].subtracting(listed)
    apps[instance] = listed.union(gone)
    // Only a managed instance can confirm an uninstall. Keep its record while
    // an external engine is the other owner.
    return gone.subtracting(apps[Self.attached] ?? [])
  }

  /// Records a list from an external engine. It could be a different Android
  /// each time, so a missing app says nothing.
  public mutating func replaceAttached(_ listed: Set<String>) {
    apps[Self.attached] = listed
  }

  /// Forgets confirmed uninstalls and removes launchers with no owner left.
  /// Keep the last owner if removal fails so the next sync checks again.
  public mutating func forget(
    _ removed: Set<String>, instance: String, removeLauncher: (String) throws -> Void
  ) {
    guard !needsInventory else { return }
    let known = apps[instance, default: []].intersection(removed)
    apps[instance]?.subtract(known)
    let unowned = apps.values.reduce(known) { $0.subtracting($1) }
    for id in unowned {
      do {
        try removeLauncher(id)
      } catch {
        apps[instance]?.insert(id)
      }
    }
  }

  /// Release every claim when the instance goes to the Trash. A failed move
  /// keeps its claim for the same recheck as a failed uninstall.
  public mutating func forget(instance: String, removeLauncher: (String) throws -> Void) -> Bool {
    guard !needsInventory else { return false }
    guard let listed = apps[instance] else { return true }
    forget(listed, instance: instance, removeLauncher: removeLauncher)
    guard apps[instance]?.isEmpty == true else { return false }
    apps[instance] = nil
    return true
  }

  /// Hands the apps of deleted instances to `heir`, whose next list settles
  /// whether they still exist.
  public mutating func retire(into heir: String, where isDeleted: (String) -> Bool) {
    guard !needsInventory else { return }
    for (instance, listed) in apps
    where instance != heir && instance != Self.attached && isDeleted(instance) {
      apps[heir, default: []].formUnion(listed)
      apps[instance] = nil
    }
  }
}
