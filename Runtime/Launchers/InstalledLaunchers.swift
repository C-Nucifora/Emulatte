import Foundation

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

  /// Only for deciding whether to warn after a damaged ledger. A partial
  /// inventory cannot establish absence and never authorizes a removal.
  static func confirmsAbsence(
    of owner: LauncherOwner, in root: URL, isWanted: () -> Bool = { true },
    read: (URL) throws -> Item?
  ) -> Bool {
    guard isWanted() else { return false }
    var info = stat()
    guard lstat(root.path, &info) == 0 else { return errno == ENOENT && isWanted() }
    guard info.st_mode & S_IFMT == S_IFDIR, isWanted() else { return false }
    let files = FileManager.default
    do {
      for name in try files.contentsOfDirectory(atPath: root.path) {
        // A bundle dragged out of its identity folder cannot be attributed.
        guard !name.lowercased().hasSuffix(".app") else { return false }
        let folder = root.appending(component: name)
        guard isWanted(), lstat(folder.path, &info) == 0 else { return false }
        if info.st_mode & S_IFMT == S_IFREG { continue }
        guard info.st_mode & S_IFMT == S_IFDIR, isWanted() else { return false }
        for app in try files.contentsOfDirectory(atPath: folder.path) {
          guard isWanted() else { return false }
          let entry = folder.appending(component: app)
          if app.lowercased().hasSuffix(".app") {
            guard let item = try read(entry), item.owner != owner else { return false }
          } else {
            // A deeper folder could hide a launcher. Don't walk unrelated trees.
            guard lstat(entry.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
          }
        }
      }
      return isWanted()
    } catch {
      return false
    }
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
