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

  /// `hasLauncher` says which apps have one already. Those keep it, and it counts.
  /// So does every launcher in `elsewhere`, which other instances have.
  public static func automatic(
    in listed: [LauncherApp], elsewhere: Int, hasLauncher: (LauncherApp) -> Bool
  ) -> Set<LauncherApp> {
    let kept = listed.filter(hasLauncher)
    var allowed = Set(kept)
    var perPackage = Dictionary(grouping: allowed, by: \.package).mapValues(\.count)
    for app in listed where !allowed.contains(app) {
      guard allowed.count + elsewhere < total else { break }
      guard perPackage[app.package, default: 0] < Self.perPackage else { continue }
      perPackage[app.package, default: 0] += 1
      allowed.insert(app)
    }
    return allowed
  }
}
