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
      self.activity = activity
      self.isNamed = isNamed
    }
  }

  private let items: [Item]

  public init(_ items: [Item] = []) { self.items = items }

  /// Whether another Android has a launcher for this package. Its icons may
  /// then need a badge.
  public func sharesPackage(_ package: String, of owner: LauncherOwner) -> Bool {
    items.contains { $0.package == package && ($0.owner == owner ? $0.isNamed : true) }
  }

  /// Names the instance if the same app already has a launcher elsewhere. A
  /// launcher that exists keeps its choice, so only a new name for the instance
  /// can change what people see.
  public func naming(_ app: LauncherApp, instance: String) -> LauncherApp {
    // Launchers record the full class name, and Android may list a short one.
    let activity = LauncherApp.fullActivity(app.activity, package: app.package)
    let same = items.filter { $0.package == app.package && $0.activity == activity }
    let own = same.first { $0.owner == app.owner }
    var app = app
    app.instanceName = (own?.isNamed ?? !same.isEmpty) ? instance : nil
    return app
  }

  /// How many launchers belong to any other Android.
  public func count(besides owner: LauncherOwner) -> Int {
    items.count { $0.owner != owner }
  }
}
