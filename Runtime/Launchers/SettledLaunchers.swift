/// The apps whose launcher and icon were checked during this Android session.
///
/// A refreshed list then costs work only for the apps that changed. Opening an
/// app still checks its launcher in full.
public struct SettledLaunchers: Sendable {
  private var settled: Set<LauncherApp> = []

  public init() {}

  /// Returns the listed apps to work on, in their order, and forgets the ones
  /// that are gone. A guest that sends no versions can't say that an app
  /// changed, so its apps always count.
  public mutating func changed(in listed: [LauncherApp]) -> [LauncherApp] {
    settled.formIntersection(listed)
    return listed.filter { $0.versionCode == 0 || !settled.contains($0) }
  }

  public mutating func settle(_ app: LauncherApp) { settled.insert(app) }
}
