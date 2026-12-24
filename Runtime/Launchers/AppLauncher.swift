import Darwin
import Foundation

/// Generates the macOS app bundle that stands for one Android activity.
///
/// ```swift
/// let app = try AppLauncher.make(
///   in: launchers, executable: program, package: "com.example.notes",
///   activity: ".MainActivity", label: "Notes", iconPNG: nil)
/// ```
///
/// Each package and activity pair gets its own folder in `directory`, holding
/// one `<label>.app`. The bundle is signed ad hoc, which is for development on
/// this Mac only. Nothing is registered or launched.
public struct AppLauncher {
  /// Creates or updates the launcher and returns the URL of its `.app`.
  ///
  /// The bundle's `Info.plist` carries `PlayerPackage`, `PlayerActivity` and
  /// `PlayerLabel`. An activity written as `.Name` or `Name` is stored with the
  /// package in front. A bundle whose inputs have not changed and whose
  /// signature still verifies is left as it is. Each launcher carries the
  /// manager's licence and attribution files, even when it has no icon.
  ///
  /// Blocks while it hashes, writes and runs `codesign`, so call it off the
  /// main thread. Calls for the same activity take turns.
  ///
  /// - Parameters:
  ///   - executable: The manager's self-contained Mach-O program.
  ///   - label: Untrusted text. It is cleaned before it names anything.
  /// - Throws: If the manager's notices are unavailable, the destination is
  ///   unsafe, or the launcher cannot be built and signed.
  public static func make(
    in directory: URL,
    executable: URL,
    package: String,
    activity: String,
    label: String,
    iconPNG: Data?
  ) throws -> URL {
    let identity = try LauncherIdentity(package: package, activity: activity)
    let bundle = try LauncherBundle(
      identity: identity, executable: executable, label: label, iconPNG: iconPNG)

    let folder = try LockedFolder(
      directory.standardizedFileURL.appending(path: identity.key, directoryHint: .isDirectory))
    defer { folder.unlock() }
    return try folder.publish(bundle)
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
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw NoticeError.invalid(url) }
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
        "Emulatte cannot copy its licence notices. Check \(url.path)."
      }
    }
  }
}

/// The folder of one identity, held exclusively until `unlock()`.
private struct LockedFolder {
  private static let stagingPrefix = ".staging-"

  private static func isStaging(_ name: String) -> Bool {
    name.hasPrefix(stagingPrefix)
      && UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil
  }

  private let url: URL
  private let descriptor: Int32

  init(_ url: URL) throws {
    let parent = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    guard try FileStatus(parent)?.kind == S_IFDIR else {
      throw AppLauncherError.unsafeDirectory(parent)
    }
    if mkdir(url.path, 0o755) != 0, errno != EEXIST {
      throw AppLauncherError.system("mkdir", errno)
    }
    let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw AppLauncherError.unsafeDirectory(url) }

    var status = stat()
    guard fstat(descriptor, &status) == 0, status.st_uid == getuid(),
      flock(descriptor, LOCK_EX) == 0
    else {
      close(descriptor)
      throw AppLauncherError.unsafeDirectory(url)
    }
    self.url = url
    self.descriptor = descriptor
  }

  func unlock() {
    close(descriptor)
  }

  /// Builds beside the destination, then moves the result into place in one
  /// step, so a failed build leaves the earlier bundle's contents as they were.
  func publish(_ bundle: LauncherBundle) throws -> URL {
    let files = FileManager.default
    let destination = url.appending(path: bundle.fileName, directoryHint: .isDirectory)
    let names = try files.contentsOfDirectory(atPath: url.path)
    // A killed process may leave the old app here after a swap. A staging
    // name alone is not enough to justify removing the folder's contents.
    for name in names where Self.isStaging(name) {
      let stale = url.appending(path: name)
      guard try FileStatus(stale)?.kind == S_IFDIR else { continue }
      let entries = try files.contentsOfDirectory(atPath: stale.path)
      if let app = entries.first {
        guard entries.count == 1, app.hasSuffix(".app"),
          try bundle.owns(stale.appending(path: app))
        else { continue }
      }
      try files.removeItem(at: stale)
    }

    let destinationExists = try FileStatus(destination) != nil
    if destinationExists, try !bundle.owns(destination) {
      throw AppLauncherError.occupied(destination)
    }
    // Looks at the names on disk, which differ after a new label or a rename.
    let previous: String?
    if destinationExists && names.contains(bundle.fileName) {
      previous = bundle.fileName
    } else {
      previous = try names.first { name in
        guard name.hasSuffix(".app"), !name.hasPrefix(".") else { return false }
        return try bundle.owns(url.appending(path: name, directoryHint: .isDirectory))
      }
    }
    if let previous {
      if previous != bundle.fileName,
        rename(url.appending(path: previous).path, destination.path) != 0
      {
        throw AppLauncherError.system("rename", errno)
      }
      if try bundle.isCurrent(destination) { return destination }
    }

    let staging = url.appending(
      path: Self.stagingPrefix + UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: staging) }
    let built = staging.appending(path: bundle.fileName, directoryHint: .isDirectory)
    try bundle.write(to: built)

    // A swap leaves the old bundle in `staging`, to be removed with it.
    let flags = previous == nil ? RENAME_EXCL : RENAME_SWAP
    guard renamex_np(built.path, destination.path, UInt32(flags)) == 0 else {
      throw AppLauncherError.system("rename", errno)
    }
    return destination
  }
}
