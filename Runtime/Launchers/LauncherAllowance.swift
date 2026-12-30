/// Which apps get a launcher without being opened.
///
/// An Android app chooses how many entries it has and what they are called, and
/// each launcher is a signed bundle with its own copy of the program. Beyond
/// these numbers an app is only in the library, and gets a launcher the first
/// time the user opens it from there.
public enum LauncherAllowance {
  /// Of the 98 apps in Tests/Compatibility, 96 have one entry and two have two.
  public static let perPackage = 4
  /// Android asks before it installs each package, so this only matters if
  /// Android itself is lying. All instances share it.
  public static let total = 256

  /// `hasLauncher` says which apps have one already. Those keep it. Every bundle
  /// in `installed` counts, whoever it belongs to and whether or not Android
  /// still lists its app. `admits` decides again when one goes in place.
  public static func automatic(
    in listed: [LauncherApp], installed: InstalledLaunchers, hasLauncher: (LauncherApp) -> Bool
  ) -> Set<LauncherApp> {
    guard let owner = listed.first?.owner else { return [] }
    var allowed = Set(listed.filter(hasLauncher))
    var activities = installed.activities(of: owner)
    // One can have been made since the count.
    let new = allowed.count { activities[$0.package]?.contains($0.component) != true }
    var total = installed.total + new
    for app in allowed { activities[app.package, default: []].insert(app.component) }
    for app in listed where !allowed.contains(app) {
      guard total < Self.total else { break }
      guard activities[app.package, default: []].count < perPackage else { continue }
      activities[app.package, default: []].insert(app.component)
      allowed.insert(app)
      total += 1
    }
    return allowed
  }

  /// Whether there is still room for a launcher that isn't there yet.
  static func admits(_ app: LauncherApp, in installed: InstalledLaunchers) -> Bool {
    installed.total < total
      && installed.activities(of: app.owner)[app.package, default: []].count < perPackage
  }
}
