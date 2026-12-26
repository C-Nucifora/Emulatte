/// Remembers which apps each Android instance has listed, to tell an app that
/// was uninstalled from one that never had a launcher.
///
/// Every instance has launchers of its own, so what one instance lists says
/// nothing about another's. Android leaves an app out of its list for a moment
/// while it updates it, so one list is never enough. Ask again before removing
/// anything.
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

  /// Lists from before every spelling of an activity counted as one app.
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    rebuilding = try values.decodeIfPresent(Bool.self, forKey: .rebuilding)
    apps = try values.decode([String: Set<String>].self, forKey: .apps).mapValues(Self.canonical)
  }

  private static func canonical(_ ids: Set<String>) -> Set<String> {
    Set(
      ids.map { id in
        guard let slash = id.firstIndex(of: "/") else { return id }
        let package = String(id[..<slash])
        let activity = String(id[id.index(after: slash)...])
        return package + "/" + LauncherApp.fullActivity(activity, package: package)
      })
  }

  public enum Step: Equatable, Sendable {
    case done
    case recheck(Set<String>)
    case remove(Set<String>, instance: String)
  }

  /// Record every list, even if the work to make its launchers never starts.
  /// The follow-up can confirm an absence but cannot request another list.
  public mutating func record(
    _ listed: Set<String>, instance: String?, confirming missing: Set<String>? = nil
  ) -> Step {
    if needsInventory {
      // Keep claims made since recovery even if an app disappears while
      // another instance still owes us its first list.
      if let instance {
        apps[instance, default: []].formUnion(Self.canonical(listed))
      } else {
        replaceAttached(listed)
      }
      return .done
    }
    guard let instance else {
      replaceAttached(listed)
      return .done
    }
    let absent = update(listed, instance: instance)
    guard let missing else { return absent.isEmpty ? .done : .recheck(absent) }
    let confirmed = absent.intersection(Self.canonical(missing))
    return confirmed.isEmpty ? .done : .remove(confirmed, instance: instance)
  }

  /// Returns the apps to check again in this instance.
  public mutating func update(_ listed: Set<String>, instance: String) -> Set<String> {
    let listed = Self.canonical(listed)
    let gone = apps[instance, default: []].subtracting(listed)
    apps[instance] = listed.union(gone)
    return gone
  }

  /// Records a list from an external engine. It could be a different Android
  /// each time, so a missing app says nothing.
  public mutating func replaceAttached(_ listed: Set<String>) {
    apps[Self.attached] = Self.canonical(listed)
  }

  /// Forgets confirmed uninstalls and removes their launchers. Keep the claim
  /// if removal fails so the next sync checks again.
  public mutating func forget(
    _ removed: Set<String>, instance: String, removeLauncher: (String) throws -> Void
  ) {
    guard !needsInventory else { return }
    for id in apps[instance, default: []].intersection(Self.canonical(removed)) {
      do {
        try removeLauncher(id)
        apps[instance]?.remove(id)
      } catch {}
    }
  }

  /// Release every claim when the instance goes to the Trash. A failed move
  /// keeps its claim for another try. Returns whether nothing is left.
  public mutating func forget(instance: String, removeLauncher: (String) throws -> Void) -> Bool {
    guard !needsInventory else { return false }
    forget(apps[instance, default: []], instance: instance, removeLauncher: removeLauncher)
    guard apps[instance]?.isEmpty != false else { return false }
    apps[instance] = nil
    return true
  }

  /// The instances whose launchers are left over.
  public func deleted(where isDeleted: (String) -> Bool) -> [String] {
    guard !needsInventory else { return [] }
    return apps.keys.filter { $0 != Self.attached && isDeleted($0) }.sorted()
  }

  /// Tries every leftover launcher once more, without a list from Android. Returns
  /// the instances it worked on. What fails keeps its claim for the next time.
  public mutating func retryCleanup(
    where isDeleted: (String) -> Bool, removeLauncher: (_ instance: String, _ id: String) throws -> Void
  ) -> [String] {
    let left = deleted(where: isDeleted)
    for instance in left {
      _ = forget(instance: instance) { id in
        // Restoring the instance ends this, also halfway through its launchers.
        guard isDeleted(instance) else { throw CancellationError() }
        try removeLauncher(instance, id)
      }
    }
    return left
  }

  /// Takes the results of `retryCleanup` from a copy. An instance that is back can
  /// have listed its apps since, and then this one knows better.
  public mutating func adopt(
    _ instances: [String], from other: LauncherLedger, where isDeleted: (String) -> Bool
  ) {
    for instance in instances where isDeleted(instance) { adopt(instance, from: other) }
  }

  /// Takes one instance's claims from a copy that removed launchers meanwhile.
  public mutating func adopt(_ instance: String, from other: LauncherLedger) {
    guard !needsInventory, !other.needsInventory else { return }
    apps[instance] = other.apps[instance]
  }
}
