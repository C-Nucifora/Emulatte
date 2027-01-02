/// The apps whose launcher and icon were checked during this Android session.
///
/// A refreshed list then costs work only for the apps that changed. Opening an
/// app still checks its launcher in full.
public struct SettledLaunchers: Sendable {
  private var settled: Set<LauncherApp> = []
  private var installs: [String: Int] = [:]

  public init() {}

  /// A reinstall can change the artwork without changing any launcher metadata.
  public mutating func installed(_ package: String) {
    installs[package, default: 0] += 1
    settled = settled.filter { $0.package != package }
  }

  /// Check this again after waiting for an icon or writing a launcher.
  public func installation(of package: String) -> Int { installs[package, default: 0] }

  /// Returns the listed apps to work on, in their order, and forgets the ones
  /// that are gone. A guest that sends no versions can't say that an app
  /// changed, so its apps always count.
  public mutating func changed(in listed: [LauncherApp]) -> [LauncherApp] {
    settled.formIntersection(listed)
    return listed.filter { $0.versionCode == 0 || !settled.contains($0) }
  }

  public mutating func settle(_ app: LauncherApp) { settled.insert(app) }
}

/// Android supplies one icon per package. If a lookup fails, wait for the
/// other activities in this refresh before falling back to the file on disk.
package struct PendingLauncherIcons {
  private struct Key: Hashable {
    let owner: LauncherOwner
    let package: String
    let version: Int64

    init(_ app: LauncherApp) {
      owner = app.owner
      package = app.package
      version = app.versionCode
    }
  }

  private var remaining: [Key: Int] = [:]
  private var waiting: [Key: [LauncherApp]] = [:]

  package init(_ apps: Set<LauncherApp>) {
    for app in apps { remaining[Key(app), default: 0] += 1 }
  }

  /// A successful lookup supplies every waiting launcher. If all lookups
  /// fail, each launcher keeps its own file.
  package mutating func ready(_ app: LauncherApp, hasIcon: Bool) -> [LauncherApp] {
    let key = Key(app)
    remaining[key, default: 0] -= 1
    if !hasIcon, remaining[key, default: 0] > 0 {
      waiting[key, default: []].append(app)
      return []
    }
    return (waiting.removeValue(forKey: key) ?? []) + [app]
  }
}
