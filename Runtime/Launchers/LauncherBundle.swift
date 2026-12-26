import Darwin
import Foundation

/// The contents of one launcher, and the checks on a bundle already on disk.
///
/// Nothing in an existing bundle is taken on trust. `verify` works out what
/// Emulatte would write now and compares every file with it.
struct LauncherBundle {
  static let executable = "Contents/MacOS/PlayerLauncher"
  private static let seal = "Contents/_CodeSignature/CodeResources"
  private static let icon = "Contents/Resources/AppIcon.icns"
  /// True once the shown name has had its suffix. The launcher is the only
  /// record of that, so it goes when the Android app does.
  private static let suffixKey = "PlayerNameHasSuffix"
  /// The instance's name, in a launcher that shows it. Kept like the suffix.
  private static let instanceNameKey = "PlayerInstanceName"

  private(set) var app: LauncherApp
  let identity: LauncherIdentity
  let program: LauncherProgram
  private var icns: Data?
  private let notices: [LauncherNotice]

  init(app: LauncherApp, program: LauncherProgram, icns: Data?) throws {
    self.app = app
    self.program = program
    self.icns = icns
    identity = try LauncherIdentity(
      owner: app.owner, package: app.package, activity: app.activity)
    notices = try LauncherNotice.load()
  }

  /// Reads back what the bundle at `url` says about itself, to rebuild it or to
  /// check the rest of it. The values are cleaned like any other untrusted text.
  init?(reading url: URL, program: LauncherProgram) throws {
    guard let info = try Self.info(of: url),
      let owner = (info[AppLauncher.instanceKey] as? String).flatMap(LauncherOwner.init),
      let package = info["PlayerPackage"] as? String,
      let activity = info["PlayerActivity"] as? String,
      let label = info["PlayerLabel"] as? String
    else { return nil }
    try self.init(
      app: LauncherApp(
        owner: owner, package: package, activity: activity, label: label,
        category: info["PlayerCategory"] as? Int ?? -1,
        versionName: info["CFBundleShortVersionString"] as? String ?? "",
        versionCode: (info["CFBundleVersion"] as? String).flatMap(Int64.init) ?? 0),
      program: program, icns: nil)
    try keepIconAndSuffix(of: url)
  }

  /// Without an icon from Android, the one already in the bundle has to do. A
  /// suffix stays even if the Mac app is gone, so a name changes at most once.
  /// The instance's name stays too, until the caller has a newer one.
  mutating func keepIconAndSuffix(of url: URL) throws {
    let info = try Self.info(of: url)
    if info?[Self.suffixKey] as? Bool == true { app.sharesMacName = true }
    if app.instanceName == nil { app.instanceName = info?[Self.instanceNameKey] as? String }
    let icon = url.appending(path: Self.icon)
    guard icns == nil, try FileStatus(icon)?.kind == S_IFREG else { return }
    icns = try LauncherReader.read(icon, limit: LauncherReader.resource)
  }

  /// Adds the suffix if a Mac app has this name by now.
  mutating func compare(with mac: MacAppNames) {
    if mac.contains(app.label) { app.sharesMacName = true }
  }

  /// The name for a new bundle. An existing one keeps the name it has.
  var fileName: String {
    LauncherName.file(LauncherName.display(app.label)).precomposedStringWithCanonicalMapping
  }

  /// Every file apart from the program and the signature, by its path.
  ///
  /// A Dock pin follows the bundle's path, so the file keeps its first name when
  /// Android changes the label. `InfoPlist.strings` then supplies the new name.
  /// macOS shows it only while `CFBundleDisplayName` matches the file's name.
  /// The suffix for a Mac app of the same name is added there too.
  private func contents(named fileName: String) throws -> [String: Data] {
    let label = LauncherName.display(app.label)
    let shown = app.shownName
    var info: [String: Any] = [
      "CFBundleDevelopmentRegion": "en",
      // A URL can hand back accents in another Unicode form.
      "CFBundleDisplayName":
        (fileName.precomposedStringWithCanonicalMapping as NSString).deletingPathExtension,
      "CFBundleExecutable": (Self.executable as NSString).lastPathComponent,
      "CFBundleIdentifier": identity.bundleIdentifier,
      "CFBundleInfoDictionaryVersion": "6.0",
      "CFBundleName": shown,
      "CFBundlePackageType": "APPL",
      "CFBundleShortVersionString": app.displayVersion,
      "CFBundleVersion": String(max(app.versionCode, 1)),
      "LSApplicationCategoryType": AndroidCategory(android: app.category).macType,
      "LSHasLocalizedDisplayName": true,
      "LSMinimumSystemVersion": "15.0",
      // Spotlight finds the app by these words as well as by its name.
      "MDItemKeywords": "Android, \(identity.package)",
      "NSHighResolutionCapable": true,
      "NSPrincipalClass": "NSApplication",
      "PlayerActivity": identity.activity,
      "PlayerCategory": app.category,
      AppLauncher.instanceKey: app.owner.text,
      "PlayerLabel": label,
      "PlayerPackage": identity.package,
    ]
    var files: [String: Data] = [:]
    if app.sharesMacName { info[Self.suffixKey] = true }
    if let name = app.instanceName.flatMap(LauncherName.instance) {
      info[Self.instanceNameKey] = name
    }
    if let manager = program.manager { info[AppLauncher.managerKey] = manager }
    if let icns {
      info["CFBundleIconFile"] = "AppIcon"
      files[Self.icon] = icns
    }
    for notice in notices { files["Contents/Resources/\(notice.path)"] = notice.data }
    files["Contents/Resources/en.lproj/InfoPlist.strings"] = try Self.plist([
      "CFBundleDisplayName": shown, "CFBundleName": shown,
    ])
    files["Contents/Info.plist"] = try Self.plist(info)
    return files
  }

  private static func limit(for path: String) -> Int {
    path.hasSuffix(".plist") || path.hasSuffix(".strings") || path == seal
      ? LauncherReader.plist : LauncherReader.resource
  }

  /// Check every known file before a difference elsewhere can cause a rebuild
  /// or a cleanup. A program name alone cannot establish ownership.
  static func owns(_ url: URL, identity: LauncherIdentity, executableLimit: Int) throws -> Bool {
    guard try FileStatus(url)?.kind == S_IFDIR else { return false }
    guard let identifier = try info(of: url)?["CFBundleIdentifier"] as? String else {
      throw LauncherReader.Unreadable(url: url)
    }
    guard identifier == identity.bundleIdentifier else { return false }
    let paths = [
      executable, seal, icon, "Contents/Resources/en.lproj/InfoPlist.strings",
      "Contents/Resources/LICENSE", "Contents/Resources/NOTICE",
      "Contents/Resources/AvoPackages/LICENSE", "Contents/Resources/AvoPackages/NOTICE",
      "Contents/Resources/AvoPackages/README.md",
    ]
    for path in paths {
      let item = url.appending(path: path)
      guard try FileStatus(item) != nil else { continue }
      let limit = path == executable ? executableLimit : Self.limit(for: path)
      try LauncherReader.openFile(item, limit: limit) { _, _ in }
    }
    return true
  }

  /// What a launcher in `folder` says about itself, for `InstalledLaunchers`.
  static func item(at url: URL, isWanted: () -> Bool = { true }) throws -> InstalledLaunchers.Item? {
    guard let info = try info(of: url, isWanted: isWanted),
      let owner = (info[AppLauncher.instanceKey] as? String).flatMap(LauncherOwner.init),
      let package = info["PlayerPackage"] as? String,
      let activity = info["PlayerActivity"] as? String,
      let identity = try? LauncherIdentity(owner: owner, package: package, activity: activity),
      identity.key == url.deletingLastPathComponent().lastPathComponent,
      info["CFBundleIdentifier"] as? String == identity.bundleIdentifier
    else { return nil }
    return InstalledLaunchers.Item(
      owner: owner, package: package, activity: identity.activity,
      isNamed: info[instanceNameKey] != nil)
  }

  /// The identity of a launcher from before launchers belonged to an instance,
  /// or nil for anything else. The bundle's own contents have to give the name of
  /// the folder it is in, as Emulatte made it then. Nothing here follows a link.
  static func unbound(at url: URL) throws -> LauncherIdentity? {
    let folder = url.deletingLastPathComponent()
    guard url.pathExtension == "app", try FileStatus(folder)?.kind == S_IFDIR,
      let info = try info(of: url), info[AppLauncher.instanceKey] == nil,
      let package = info["PlayerPackage"] as? String,
      let activity = info["PlayerActivity"] as? String,
      try FileStatus(url.appending(path: "Contents/MacOS"))?.kind == S_IFDIR,
      try FileStatus(url.appending(path: executable))?.kind == S_IFREG,
      let identity = try? LauncherIdentity(owner: nil, package: package, activity: activity),
      identity.key == folder.lastPathComponent,
      info["CFBundleIdentifier"] as? String == identity.bundleIdentifier
    else { return nil }
    return identity
  }

  /// Compares the bundle at `url` with what would be written there now. Returns
  /// the hash of its code if they agree, or nil if anything at all differs.
  func verify(_ url: URL) throws -> Data? {
    let expected = try contents(named: url.lastPathComponent)
    var paths: [String: mode_t] = [:]
    for path in [Array(expected.keys), [Self.executable, Self.seal]].joined() {
      paths[path] = S_IFREG
      var folder = (path as NSString).deletingLastPathComponent
      while !folder.isEmpty {
        paths[folder] = S_IFDIR
        folder = (folder as NSString).deletingLastPathComponent
      }
    }
    guard try FileStatus(url)?.kind == S_IFDIR else { return nil }
    for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
      guard let kind = paths.removeValue(forKey: path),
        try FileStatus(url.appending(path: path))?.kind == kind
      else { return nil }
    }
    guard paths.isEmpty else { return nil }

    for (path, data) in expected {
      let file = url.appending(path: path)
      guard try LauncherReader.read(file, limit: Self.limit(for: path)) == data else { return nil }
    }
    let binary = url.appending(path: Self.executable)
    guard FileManager.default.isExecutableFile(atPath: binary.path),
      try program.matches(binary)
    else { return nil }
    return CodeSignature.hash(of: url, identifier: identity.bundleIdentifier)
  }

  /// Writes, signs and checks the bundle at `url`, which must not exist.
  func write(to url: URL) throws {
    let files = FileManager.default
    var expected = try contents(named: url.lastPathComponent)
    expected[Self.executable] = program.data
    for (path, data) in expected {
      let file = url.appending(path: path)
      try files.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file, options: .withoutOverwriting)
    }
    try files.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: url.appending(path: Self.executable).path)
    try CodeSignature.signAdHoc(url)
    guard try verify(url) != nil else {
      throw AppLauncherError.signingFailed("The finished launcher did not pass its own check.")
    }
  }

  private static func plist(_ values: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
  }

  private static func info(of url: URL, isWanted: () -> Bool = { true }) throws -> [String: Any]? {
    let plist = url.appending(path: "Contents/Info.plist")
    guard isWanted(), try FileStatus(url)?.kind == S_IFDIR,
      isWanted(), try FileStatus(url.appending(path: "Contents"))?.kind == S_IFDIR,
      isWanted(), try FileStatus(plist)?.kind == S_IFREG
    else { return nil }
    let data = try LauncherReader.read(plist, limit: LauncherReader.plist, isWanted: isWanted)
    guard let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { throw LauncherReader.Unreadable(url: url) }
    return info
  }
}

extension LauncherProgram {
  init(contentsOf url: URL) throws {
    guard try FileStatus(url)?.kind == S_IFREG, let program = Self(try Data(contentsOf: url))
    else { throw AppLauncherError.invalidExecutable(url) }
    self = program
    manager = CodeSignature.requirement(for: url)
  }
}

/// What `lstat` reports, so a symbolic link is seen as a link.
struct FileStatus {
  let kind: mode_t
  let inode: ino_t
  let size: Int

  /// Returns nil if nothing is at `url`.
  init?(_ url: URL) throws {
    var status = stat()
    guard lstat(url.path, &status) == 0 else {
      if errno == ENOENT || errno == ENOTDIR { return nil }
      throw AppLauncherError.system("lstat", errno)
    }
    kind = status.st_mode & S_IFMT
    inode = status.st_ino
    size = Int(status.st_size)
  }
}
