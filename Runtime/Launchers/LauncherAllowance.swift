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
  /// still lists its app.
  public static func automatic(
    in listed: [LauncherApp], installed: InstalledLaunchers, hasLauncher: (LauncherApp) -> Bool
  ) -> Set<LauncherApp> {
    guard let owner = listed.first?.owner else { return [] }
    var allowed = Set(listed.filter(hasLauncher))
    var total = max(installed.total, allowed.count)
    var activities = installed.activities(of: owner)
    for app in allowed { activities[app.package, default: []].insert(app.activity) }
    for app in listed where !allowed.contains(app) {
      guard total < Self.total else { break }
      guard activities[app.package, default: []].count < perPackage else { continue }
      activities[app.package, default: []].insert(app.activity)
      allowed.insert(app)
      total += 1
    }
    return allowed
  }
}
