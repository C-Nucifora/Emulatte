import CoreServices
import Darwin
import Foundation

// The window smoke test compiles these files and FileLocks as one module.
#if canImport(FileLocks)
  import FileLocks
#endif

/// Generates, checks and removes the macOS app bundles that stand for Android
/// activities.
///
/// ```swift
/// let app = LauncherApp(
///   owner: .instance(id), package: "com.example.notes", activity: ".Main", label: "Notes")
/// let launcher = try AppLauncher.make(in: folder, executable: program, app: app, icns: nil)
/// if launcher.changed { AppLauncher.announce(launcher.url) }
/// ```
///
/// Each package and activity pair in each Android instance gets its own folder in
/// `directory`, holding one `.app`. Two apps with the same label therefore never
/// meet, and neither does one app in two instances. The bundle is signed ad hoc, which is for development on this Mac only.
///
/// These calls block while they read, write and sign. Keep them off the main
/// thread and off Swift's cooperative pool, which signature checks can starve.
/// Calls for the same activity take turns.
public enum AppLauncher {
  public struct Launcher: Sendable {
    public let url: URL
    /// False if the bundle on disk was already exactly right.
    public let changed: Bool
  }

  /// The program every launcher holds, which for now is all of Emulatte. Point
  /// this at a separate launcher program once the app has one.
  public static var program: URL {
    get throws {
      guard let program = Bundle.main.executableURL else {
        throw AppLauncherError.invalidExecutable(Bundle.main.bundleURL)
      }
      return program
    }
  }

  /// Makes sure the launcher on disk is what this copy of Emulatte would write,
  /// and returns it. Anything that differs, down to one byte, is rebuilt first.
  ///
  /// The bundle keeps the path it was first given, even if the label changes. It
  /// also keeps a suffix it was once given for sharing its name with a Mac app.
  ///
  /// - Parameters:
  ///   - executable: The manager's self-contained arm64 program.
  ///   - icns: The finished icon from `LauncherIconCache`, or nil if Android
  ///     could not supply one. The launcher then keeps any icon it has.
  ///   - isAutomatic: Nobody asked for this launcher, so `LauncherAllowance` has
  ///     the last word when a new one goes in place.
  ///   - isCurrent: Checked under the folder lock, before publishing a waiting
  ///     request that a newer installation may have superseded.
  /// - Throws: If the manager's notices are unavailable, the destination is
  ///   unsafe, or the launcher cannot be built and signed.
  public static func make(
    in directory: URL, executable: URL, app: LauncherApp, icns: Data?, isAutomatic: Bool = false,
    isCurrent: @Sendable () -> Bool = { true }
  ) throws -> Launcher {
    let bundle = try LauncherBundle(
      app: app, program: LauncherProgram(contentsOf: executable), icns: icns)
    guard let folder = try LockedFolder(for: bundle.identity, in: directory, create: true)
    else { throw AppLauncherError.unsafeDirectory(directory) }
    defer { folder.unlock() }
    guard isCurrent() else { throw CancellationError() }
    do {
      return try folder.publish(bundle, isAutomatic: isAutomatic)
    } catch AppLauncherError.noRoom {
      folder.removeIfEmpty()
      throw AppLauncherError.noRoom
    }
  }

  /// Whether the bundle at `url` is where `make` put it. macOS can start a copy
  /// from anywhere, and that copy says the same about itself as the original.
  public static func isInPlace(
    _ url: URL, owner: LauncherOwner, package: String, activity: String, in directory: URL
  ) -> Bool {
    guard let identity = try? LauncherIdentity(owner: owner, package: package, activity: activity)
    else { return false }
    return isPlaced(url, in: directory, as: identity)
  }

  /// One at a time, so that two new launchers can't both take the last place.
  fileprivate static func whileCounting<Value>(
    in directory: URL, _ body: () throws -> Value
  ) throws -> Value {
    let descriptor = LockFile.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw AppLauncherError.unsafeDirectory(directory) }
    defer { close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw AppLauncherError.unsafeDirectory(directory) }
    return try body()
  }

  /// Rebuilds a launcher from its own name, version and icon. This is for when
  /// Android is not running to supply them, such as after an Emulatte update.
  /// Returns nil if the bundle does not say which app it is for.
  ///
  /// - Parameters:
  ///   - mac: The Mac apps whose names need a suffix here.
  ///   - patience: How long to keep trying after an error. macOS refuses changes
  ///     inside a bundle for a moment after its program first starts.
  public static func repair(
    _ launcher: URL, in directory: URL, executable: URL, patience: Duration
  ) throws -> Launcher? {
    try repair(launcher, in: directory, executable: executable, patience: patience, onRetry: {})
  }

  // Tests can restore write permission after the first failed attempt.
  static func repair(
    _ launcher: URL, in directory: URL, executable: URL, patience: Duration, onRetry: () -> Void
  ) throws -> Launcher? {
    let deadline = ContinuousClock.now + patience
    while true {
      do {
        return try repair(launcher, in: directory, executable: executable)
      } catch {
        guard ContinuousClock.now < deadline else { throw error }
        onRetry()
        Thread.sleep(forTimeInterval: 0.25)
      }
    }
  }

  /// Tries once.
  public static func repair(
    _ launcher: URL, in directory: URL, executable: URL, mac: MacAppNames = .none
  ) throws -> Launcher? {
    try repair(launcher, in: directory, program: LauncherProgram(contentsOf: executable), mac: mac)
  }

  private static func repair(
    _ launcher: URL, in directory: URL, program: LauncherProgram, mac: MacAppNames
  ) throws -> Launcher? {
    guard let found = try LauncherBundle(reading: launcher, program: program),
      isPlaced(launcher, in: directory, as: found.identity),
      let folder = try LockedFolder(for: found.identity, in: directory, create: false)
    else { return nil }
    defer { folder.unlock() }
    // Another call can have written a newer launcher while this one waited.
    guard var bundle = try LauncherBundle(reading: launcher, program: program),
      bundle.identity.key == found.identity.key
    else { return nil }
    bundle.compare(with: mac)
    return try folder.publish(bundle)
  }

  /// Repairs every launcher in `directory` and returns the ones that changed.
  /// Run this when the app starts. After an update the old launchers still hold
  /// the old program, which may not understand the new app.
  public static func repairAll(
    in directory: URL, executable: URL, mac: MacAppNames = .none,
    isWanted: () -> Bool = { true }
  ) -> [URL] {
    lazy var program = try? LauncherProgram(contentsOf: executable)
    var changed: [URL] = []
    guard isWanted(), (try? FileStatus(directory))?.kind == S_IFDIR else { return [] }
    for name in names(in: directory) {
      guard isWanted() else { break }
      for url in bundles(inFolder: directory.appending(path: name)) {
        // Finishes the launcher at hand. A bundle is never left half written.
        guard isWanted() else { return changed }
        guard let program else { return [] }
        let launcher = try? repair(url, in: directory, program: program, mac: mac)
        if let launcher, launcher.changed { changed.append(launcher.url) }
      }
    }
    return changed
  }

  /// Whether this app has a launcher, in whatever state.
  public static func exists(for app: LauncherApp, in directory: URL) -> Bool {
    guard
      let identity = try? LauncherIdentity(
        owner: app.owner, package: app.package, activity: app.activity)
    else { return false }
    return !bundles(inFolder: directory.appending(path: identity.key)).isEmpty
  }

  /// Deletes the launcher of an uninstalled app. Leaves anything Emulatte did
  /// not make where it is. Android can list the app again while we wait for the
  /// lock, so check that before deleting anything.
  public static func remove(
    owner: LauncherOwner, package: String, activity: String, in directory: URL,
    isCurrent: @Sendable () -> Bool = { true }
  ) throws {
    let identity = try LauncherIdentity(owner: owner, package: package, activity: activity)
    guard let folder = try LockedFolder(for: identity, in: directory, create: false)
    else { return }
    defer { folder.unlock() }
    try folder.removeLauncher(of: identity, isCurrent: isCurrent)
  }

  /// Removing an instance is reversible. Return the bundle ID even if the
  /// launcher has already gone, so its window placement can go with it. This
  /// takes duplicates in the folder too.
  ///
  /// `isCurrent` is asked right before each move. False ends this with an error,
  /// and so does a bundle that is still there afterwards. The caller then keeps
  /// its claim on the launcher and tries again.
  public static func trash(
    owner: LauncherOwner, package: String, activity: String, in directory: URL,
    isCurrent: () -> Bool = { true }
  ) throws -> (bundleID: String, appID: String) {
    let identity = try LauncherIdentity(owner: owner, package: package, activity: activity)
    if let folder = try LockedFolder(for: identity, in: directory, create: false) {
      defer { folder.unlock() }
      try folder.trashLauncher(of: identity, isCurrent: isCurrent)
    }
    guard isCurrent() else { throw CancellationError() }
    return (identity.bundleIdentifier, identity.package + "/" + identity.activity)
  }

  public struct Removed: Sendable {
    public let bundleID: String
    public let appID: String
    /// Nothing else on disk uses what is kept for this launcher.
    public let isLast: Bool
  }

  /// Moves the launcher that a person opened to the Trash. A duplicate beside it
  /// stays, because nobody was asked about that one.
  ///
  /// `isCurrent` says whether the reason still holds. It is asked right before the
  /// move, and under the lock that `make` takes.
  public static func trash(
    _ opened: OpenedBundle, owner: LauncherOwner, package: String, activity: String,
    in directory: URL, isCurrent: () -> Bool
  ) throws -> Removed {
    let identity = try LauncherIdentity(owner: owner, package: package, activity: activity)
    guard let folder = try LockedFolder(for: identity, in: directory, create: false)
    else { throw AppLauncherError.changed }
    defer { folder.unlock() }
    guard isPlaced(opened.url, in: directory, as: identity),
      let isLast = try folder.trash(opened, of: identity, isCurrent: isCurrent)
    else { throw AppLauncherError.changed }
    return Removed(
      bundleID: identity.bundleIdentifier, appID: identity.package + "/" + identity.activity,
      isLast: isLast)
  }

  /// The launchers in `directory`, and how many bundles there are in all.
  public static func installed(in directory: URL) -> InstalledLaunchers {
    let bundles = bundles(in: directory).filter {
      isKey($0.deletingLastPathComponent().lastPathComponent)
    }
    return InstalledLaunchers(
      bundles.compactMap { try? LauncherBundle.item(at: $0) }, total: bundles.count)
  }

  public static func confirmsAbsence(
    of owner: LauncherOwner, in directory: URL, isWanted: () -> Bool
  ) -> Bool {
    InstalledLaunchers.confirmsAbsence(of: owner, in: directory, isWanted: isWanted) {
      try LauncherBundle.item(at: $0, isWanted: isWanted)
    }
  }

  public struct Sweep: Sendable {
    public let removed: [URL]
    /// Everything else that is no launcher of an instance. Emulatte can't tell
    /// what it is, or couldn't move it.
    public let left: [URL]
  }

  /// Moves launchers from before they belonged to an instance to the Trash.
  ///
  /// `forget` clears what is kept for a launcher elsewhere. It goes first, so
  /// that after any failure the bundle is still there for the next try.
  public static func trashUnbound(
    in directory: URL, isWanted: () -> Bool = { true },
    forget: (_ bundleID: String, _ appID: String) throws -> Void
  ) -> Sweep {
    var removed: [URL] = []
    var left: [URL] = []
    guard (try? FileStatus(directory))?.kind == S_IFDIR else { return Sweep(removed: [], left: []) }
    for name in names(in: directory) where name != ".DS_Store" {
      guard isWanted() else { break }
      let folder = directory.appending(path: name)
      let apps = bundles(inFolder: folder)
      if apps.contains(where: { (try? LauncherBundle.item(at: $0)) != nil }) { continue }
      var isDone = false
      for app in apps {
        guard let identity = try? LauncherBundle.unbound(at: app),
          let locked = try? LockedFolder(for: identity, in: directory, create: false)
        else { continue }
        defer { locked.unlock() }
        // Look again under the lock, which also proved that the folder is ours.
        guard (try? LauncherBundle.unbound(at: app))?.key == identity.key, isWanted(),
          (try? forget(identity.bundleIdentifier, identity.package + "/" + identity.activity))
            != nil, isWanted(),
          (try? FileManager.default.trashItem(at: app, resultingItemURL: nil)) != nil
        else { continue }
        removed.append(app)
        locked.removeIfEmpty()
        isDone = true
      }
      if !isDone { left.append(folder) }
    }
    return Sweep(removed: removed, left: left)
  }

  private static func isKey(_ name: String) -> Bool {
    name.utf8.count == 32
      && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func names(in folder: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
  }

  /// Never looks through a link, which could lead to anybody's apps.
  private static func bundles(inFolder folder: URL) -> [URL] {
    guard (try? FileStatus(folder))?.kind == S_IFDIR else { return [] }
    return names(in: folder).filter { $0.hasSuffix(".app") && !$0.hasPrefix(".") }
      .map { folder.appending(path: $0) }
  }

  private static func bundles(in directory: URL) -> [URL] {
    guard (try? FileStatus(directory))?.kind == S_IFDIR else { return [] }
    return names(in: directory).flatMap { bundles(inFolder: directory.appending(path: $0)) }
  }

  /// The Android that the launcher at `url` belongs to, if `process` is running
  /// it and it is one this copy of Emulatte would write. Its name and icon come
  /// from the bundle itself, because Android may not be running to compare them
  /// with. The process can't change the answer: it is sealed in the code that
  /// the kernel started, and in the folder and bundle ID made from it.
  public static func owner(
    ofProcess process: pid_t, launcher url: URL, in directory: URL, executable: URL
  ) -> LauncherOwner? {
    app(ofProcess: process, launcher: url, in: directory, executable: executable)?.owner
  }

  /// Keep the component verified with the running program. The Finder can move
  /// the bundle or put another app at the same path while this process runs.
  public static func app(
    ofProcess process: pid_t, launcher url: URL, in directory: URL, executable: URL
  ) -> LauncherApp? {
    app(at: url, in: directory, executable: executable) {
      CodeSignature.isRunning(process, hash: $0)
    }
  }

  /// Where the bundle of a process lies. Launch Services can take a moment to know a new
  /// app, but the kernel knows what it started.
  public static func bundle(ofProcess process: audit_token_t) -> URL? {
    CodeSignature.place(of: process)
  }

  /// The same for a process that the kernel named. This is the app it may open.
  public static func app(
    ofProcess process: audit_token_t, launcher url: URL, in directory: URL, executable: URL
  ) -> LauncherApp? {
    app(at: url, in: directory, executable: executable) {
      CodeSignature.isRunning(process, hash: $0)
    }
  }

  private static func app(
    at url: URL, in directory: URL, executable: URL, isRunning: (Data) -> Bool
  ) -> LauncherApp? {
    guard let program = try? LauncherProgram(contentsOf: executable),
      let bundle = try? LauncherBundle(reading: url, program: program),
      isPlaced(url, in: directory, as: bundle.identity),
      let hash = try? bundle.verify(url), isRunning(hash)
    else { return nil }
    return bundle.app
  }

  /// The key in a launcher's `Info.plist` for the Android it belongs to.
  public static let instanceKey = "PlayerInstance"

  /// The key in a launcher's `Info.plist` for the requirement that its manager
  /// meets. The launcher's signature covers it, and a manager opens only launchers
  /// that have the right one.
  public static let managerKey = "PlayerManager"

  /// The requirement that copies of the program at `executable` meet.
  public static func managerRequirement(of executable: URL) -> String? {
    CodeSignature.requirement(for: executable)
  }

  public static func isRunning(_ process: pid_t, requirement: String) -> Bool {
    CodeSignature.isRunning(process, requirement: requirement)
  }

  public static func isRunning(_ process: audit_token_t, requirement: String) -> Bool {
    CodeSignature.isRunning(process, requirement: requirement)
  }

  /// Tells macOS about a launcher that `make` created or changed.
  ///
  /// Launch Services keeps the old name until it is forced to look again.
  /// Spotlight only looks again if the bundle's own modification date moves,
  /// which replacing `Contents` does not do.
  public static func announce(_ launcher: URL) {
    LSRegisterURL(launcher as CFURL, true)
    utimes(launcher.path, nil)
  }

  private static func isPlaced(
    _ url: URL, in directory: URL, as identity: LauncherIdentity
  ) -> Bool {
    let folder = directory.appending(path: identity.key).resolvingSymlinksInPath()
    return url.pathExtension == "app"
      && url.deletingLastPathComponent().resolvingSymlinksInPath().path == folder.path
  }
}

/// Read each notice once so the digest and signed bundle use the same bytes.
/// The source is the manager or, for debug `swift run`, its build-time checkout.
struct LauncherNotice {
  let path: String
  let data: Data

  static func load() throws -> [LauncherNotice] {
    let app = Bundle.main.bundleURL
    let root: URL
    let thirdParty: URL
    if app.pathExtension.lowercased() == "app" {
      root = try directory(directory(app, "Contents"), "Resources")
      thirdParty = root
    } else {
      #if DEBUG && SWIFT_PACKAGE
        // Unbundled `swift run` uses the checkout that built this target.
        guard #filePath.hasPrefix("/") else { throw NoticeError.needsBundle }
        root = URL(filePath: #filePath)
          .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        thirdParty = try directory(root, "ThirdParty")
      #else
        throw NoticeError.needsBundle
      #endif
    }
    let packages = try directory(thirdParty, "AvoPackages")

    func read(_ folder: URL, names: [String], prefix: String = "") throws -> [LauncherNotice] {
      try names.map { name in
        let url = folder.appending(path: name)
        guard try FileStatus(url)?.kind == S_IFREG else { throw NoticeError.invalid(url) }
        guard let data = try? LauncherReader.read(url, limit: LauncherReader.resource), !data.isEmpty
        else { throw NoticeError.invalid(url) }
        return LauncherNotice(path: prefix + name, data: data)
      }
    }
    return try read(root, names: ["LICENSE", "NOTICE"])
      + read(packages, names: ["LICENSE", "NOTICE", "README.md"], prefix: "AvoPackages/")
  }

  private static func directory(_ parent: URL, _ name: String) throws -> URL {
    let url = parent.appending(path: name)
    guard try FileStatus(url)?.kind == S_IFDIR else { throw NoticeError.invalid(url) }
    return url
  }

  private enum NoticeError: LocalizedError {
    case needsBundle
    case invalid(URL)

    var errorDescription: String? {
      switch self {
      case .needsBundle:
        "Run Tools/build-macos.sh and open Emulatte.app to create launchers."
      case .invalid(let url):
        "Emulatte cannot copy its licence notices. Check this file or folder.\n\n\(url.path)"
      }
    }
  }
}

/// The folder of one identity, held exclusively until `unlock()`.
private struct LockedFolder {
  private let url: URL
  private let descriptor: Int32

  /// Returns nil if there is no folder and `create` is false.
  init?(for identity: LauncherIdentity, in directory: URL, create: Bool) throws {
    let parent = directory.standardizedFileURL
    let url = parent.appending(path: identity.key, directoryHint: .isDirectory)
    if create {
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }
    while true {
      guard let kind = try FileStatus(parent)?.kind else { return nil }
      guard kind == S_IFDIR else { throw AppLauncherError.unsafeDirectory(parent) }
      if create, mkdir(url.path, 0o755) != 0, errno != EEXIST {
        throw AppLauncherError.system("mkdir", errno)
      }
      let descriptor = LockFile.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      guard descriptor >= 0 else {
        if errno == ENOENT {
          if create { continue }
          return nil
        }
        throw AppLauncherError.unsafeDirectory(url)
      }
      // A descriptor left open here would hold the lock until Emulatte quits.
      var isKept = false
      defer { if !isKept { close(descriptor) } }
      var status = stat()
      guard fstat(descriptor, &status) == 0, status.st_uid == getuid(),
        flock(descriptor, LOCK_EX) == 0
      else { throw AppLauncherError.unsafeDirectory(url) }
      // The previous holder may have removed the folder while this one waited.
      if try FileStatus(url)?.inode == status.st_ino {
        self.url = url
        self.descriptor = descriptor
        isKept = true
        return
      }
    }
  }

  func unlock() {
    close(descriptor)
  }

  /// Builds beside the destination, then moves the result into place in one
  /// step, so a failed build leaves the earlier launcher as it was.
  func publish(
    _ bundle: LauncherBundle, isAutomatic: Bool = false
  ) throws -> AppLauncher.Launcher {
    var bundle = bundle
    let files = FileManager.default
    let names = try files.contentsOfDirectory(atPath: url.path).sorted()
    // A killed process may have left its work here.
    for name in names where LauncherApp.isStaging(name) {
      try files.removeItem(at: url.appending(path: name))
    }
    let owned = try names.filter { name in
      try name.hasSuffix(".app") && !name.hasPrefix(".")
        && LauncherBundle.owns(
          url.appending(path: name), identity: bundle.identity, executableLimit: bundle.program.limit)
    }
    let previous = owned.first(where: { $0 == bundle.fileName }) ?? owned.first
    let name = previous ?? bundle.fileName
    let destination = url.appending(path: name, directoryHint: .isDirectory)
    if previous == nil, try FileStatus(destination) != nil {
      throw AppLauncherError.occupied(destination)
    }
    if previous != nil {
      try bundle.keepIconAndSuffix(of: destination)
      if try bundle.verify(destination) != nil {
        return AppLauncher.Launcher(url: destination, changed: false)
      }
    }

    let staging = url.appending(
      path: LauncherApp.stagingPrefix + UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: staging) }
    let built = staging.appending(path: name, directoryHint: .isDirectory)
    try bundle.write(to: built)

    guard previous != nil else {
      let directory = url.deletingLastPathComponent()
      try AppLauncher.whileCounting(in: directory) {
        // The list that chose this app may be from before the person opened others.
        guard !isAutomatic
          || LauncherAllowance.admits(bundle.app, in: AppLauncher.installed(in: directory))
        else { throw AppLauncherError.noRoom }
        try Self.move(built, to: destination, flags: RENAME_EXCL)
      }
      return AppLauncher.Launcher(url: destination, changed: true)
    }
    // A Dock pin holds a bookmark to the bundle's folder. Swapping what is
    // inside keeps that folder, so the bookmark still resolves.
    let contents = "Contents"
    try? Self.move(
      built.appending(path: contents), to: destination.appending(path: contents),
      flags: RENAME_SWAP)
    if try bundle.verify(destination) == nil {
      // Something other than `Contents` is wrong, so replace the whole bundle.
      let whole = staging.appending(path: "Whole/\(name)", directoryHint: .isDirectory)
      try files.createDirectory(
        at: whole.deletingLastPathComponent(), withIntermediateDirectories: false)
      try bundle.write(to: whole)
      try Self.move(whole, to: destination, flags: RENAME_SWAP)
    }
    return AppLauncher.Launcher(url: destination, changed: true)
  }

  func removeIfEmpty() { FolderCleanup.removeIfEmpty(url) }

  /// Returns whether that was the only bundle, or nil if something changed first.
  func trash(
    _ opened: OpenedBundle, of identity: LauncherIdentity, isCurrent: () -> Bool
  ) throws -> Bool? {
    let files = FileManager.default
    guard
      try opened.move(
        belongs: { try owns(opened.url, identity: identity) }, isCurrent: isCurrent,
        trash: { try files.trashItem(at: $0, resultingItemURL: nil) })
    else { return nil }
    // The bundle is in the Trash by now, so this is no reason to report an error.
    let left = try? files.contentsOfDirectory(atPath: url.path)
    removeIfEmpty()
    return left?.contains { $0.hasSuffix(".app") } == false
  }

  /// Moves every bundle of this launcher to the Trash, duplicates too.
  func trashLauncher(of identity: LauncherIdentity, isCurrent: () -> Bool) throws {
    let files = FileManager.default
    try FolderCleanup.trash(
      in: url, owns: { try owns($0, identity: identity) }, isCurrent: isCurrent,
      move: { try files.trashItem(at: $0, resultingItemURL: nil) })
  }

  private func owns(_ item: URL, identity: LauncherIdentity) throws -> Bool {
    let name = item.lastPathComponent
    if LauncherApp.isStaging(name) { return true }
    guard name.hasSuffix(".app") else { return false }
    let program = try AppLauncher.program
    guard let manager = try FileStatus(program), manager.kind == S_IFREG else {
      throw AppLauncherError.invalidExecutable(program)
    }
    return try LauncherBundle.owns(
      item, identity: identity, executableLimit: LauncherReader.executableLimit(sourceBytes: manager.size))
  }

  func removeLauncher(of identity: LauncherIdentity, isCurrent: () -> Bool) throws {
    let files = FileManager.default
    let owned = try files.contentsOfDirectory(atPath: url.path).filter {
      try $0 == ".DS_Store" || owns(url.appending(path: $0), identity: identity)
    }
    for name in owned {
      guard isCurrent() else { throw CancellationError() }
      if name == ".DS_Store" {
        FolderCleanup.removeFinderFile(in: url)
      } else {
        try files.removeItem(at: url.appending(path: name))
      }
    }
    // Fails if something else is in the folder, which is then not ours to delete.
    rmdir(url.path)
  }

  private static func move(_ source: URL, to destination: URL, flags: Int32) throws {
    guard renamex_np(source.path, destination.path, UInt32(flags)) == 0 else {
      throw AppLauncherError.system("rename", errno)
    }
  }
}
