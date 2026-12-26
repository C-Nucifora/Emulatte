/// The launchers on disk, for deciding names and counting them.
public struct InstalledLaunchers: Sendable {
  public struct Item: Equatable, Sendable {
    let owner: LauncherOwner
    let package: String
    let activity: String
    /// It shows the name of its instance.
    let isNamed: Bool

    public init(owner: LauncherOwner, package: String, activity: String, isNamed: Bool) {
      self.owner = owner
      self.package = package
      self.activity = LauncherApp.fullActivity(activity, package: package)
      self.isNamed = isNamed
    }
  }

  private let items: [Item]
  /// Every bundle, also one that no longer says what it is.
  let total: Int

  public init(_ items: [Item] = [], total: Int? = nil) {
    self.items = items
    self.total = max(total ?? 0, items.count)
  }

  /// All of this Android's launchers for each package, also for apps that it
  /// no longer lists. Their launchers stay until a second list confirms that.
  func activities(of owner: LauncherOwner) -> [String: Set<String>] {
    items.reduce(into: [:]) { found, item in
      if item.owner == owner { found[item.package, default: []].insert(item.activity) }
    }
  }

  /// Whether another Android has a launcher for this package. Its icons may
  /// then need a badge.
  public func sharesPackage(_ package: String, of owner: LauncherOwner) -> Bool {
    items.contains { $0.package == package && ($0.owner == owner ? $0.isNamed : true) }
  }

  /// Names the instance if the same app already has a launcher elsewhere. A
  /// launcher that exists keeps its choice, so only a new name for the instance
  /// can change what people see.
  public func naming(_ app: LauncherApp, instance: String) -> LauncherApp {
    let same = items.filter { $0.package == app.package && $0.activity == app.activity }
    let own = same.first { $0.owner == app.owner }
    var app = app
    app.instanceName = (own?.isNamed ?? !same.isEmpty) ? instance : nil
    return app
  }
}
