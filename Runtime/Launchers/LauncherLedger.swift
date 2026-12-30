/// Remembers which apps each Android instance has listed, to tell an app that
/// was uninstalled from one that never had a launcher.
///
/// Every instance has launchers of its own, so what one instance lists says
/// nothing about another's. Android leaves an app out of its list for a moment
/// while it updates it, so one list is never enough. Ask again before removing
/// anything.
public struct LauncherLedger: Codable, Equatable, Sendable {
  private static let attached = "attached"
  private var apps: [String: IDs] = [:]

  private var rebuilding: Bool?

  public init(rebuilding: Bool = false) {
    self.rebuilding = rebuilding ? true : nil
  }

  /// A damaged ledger starts empty. Each key, even one with no apps,
  /// records a fresh inventory from that owner. Older partial ledgers
  /// already stored only these claims.
  public func canCleanUp(_ instance: String) -> Bool {
    rebuilding != true || apps[instance] != nil
  }

  public typealias IDs = Set<ID>

  /// Keep the ledger's existing string format. Expand shorthand before inserting
  /// into a set, including when reading a list from an earlier release.
  public struct ID: Hashable, Codable, Sendable, ExpressibleByStringLiteral {
    let text: String

    public init(_ component: LauncherComponent) { text = component.text }

    public init(_ id: String) { text = LauncherComponent(id: id)?.text ?? id }

    public init(stringLiteral value: String) { self.init(value) }

    public init(from decoder: any Decoder) throws { self.init(try String(from: decoder)) }

    public func encode(to encoder: any Encoder) throws { try text.encode(to: encoder) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(Array(text.utf8)) }
  }

  public enum Step: Equatable, Sendable {
    case done
    case recheck(IDs)
    case remove(IDs, instance: String)
  }

  /// Record every list, even if the work to make its launchers never starts.
  /// The follow-up can confirm an absence but cannot request another list.
  public mutating func record(
    _ listed: IDs, instance: String?, confirming missing: IDs? = nil
  ) -> Step {
    guard let instance else {
      replaceAttached(listed)
      return .done
    }
    let absent = update(listed, instance: instance)
    guard let missing else { return absent.isEmpty ? .done : .recheck(absent) }
    let confirmed = absent.intersection(missing)
    return confirmed.isEmpty ? .done : .remove(confirmed, instance: instance)
  }

  /// Returns the apps to check again in this instance.
  public mutating func update(_ listed: IDs, instance: String) -> IDs {
    let gone = apps[instance, default: []].subtracting(listed)
    apps[instance] = listed.union(gone)
    return gone
  }

  /// Records a list from an external engine. It could be a different Android
  /// each time, so a missing app says nothing.
  public mutating func replaceAttached(_ listed: IDs) {
    apps[Self.attached] = listed
  }

  /// Forgets confirmed uninstalls and removes their launchers. Keep the claim
  /// if removal fails so the next sync checks again.
  public mutating func forget(
    _ removed: IDs, instance: String, removeLauncher: (String) throws -> Void
  ) {
    guard canCleanUp(instance) else { return }
    for id in apps[instance, default: []].intersection(removed) {
      do {
        try removeLauncher(id.text)
        apps[instance]?.remove(id)
      } catch {}
    }
  }

  /// Release every claim when the instance goes to the Trash. A failed move
  /// keeps its claim for another try. Returns whether nothing is left.
  public mutating func forget(instance: String, removeLauncher: (String) throws -> Void) -> Bool {
    guard canCleanUp(instance) else { return false }
    forget(apps[instance, default: []], instance: instance, removeLauncher: removeLauncher)
    guard apps[instance]?.isEmpty != false else { return false }
    apps[instance] = nil
    return true
  }

  /// The instances whose launchers are left over.
  public func deleted(where isDeleted: (String) -> Bool) -> [String] {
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

  /// Takes one instance's claims from a copy that removed launchers meanwhile.
  /// `snapshot` is what the copy started from. If the claims have changed since,
  /// the instance is back and has listed its apps, and then nothing is taken.
  public mutating func adopt(
    _ instance: String, from other: LauncherLedger, since snapshot: LauncherLedger
  ) {
    guard canCleanUp(instance),
      apps[instance] == snapshot.apps[instance] else { return }
    apps[instance] = other.apps[instance]
  }
}
