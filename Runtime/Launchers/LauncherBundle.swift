import CryptoKit
import Darwin
import Foundation

/// The contents of one launcher, and the checks on a bundle already on disk.
struct LauncherBundle {
  /// Raise this when the layout or `Info.plist` changes, to rebuild old bundles.
  private static let format = "2"
  private static let executableName = "PlayerLauncher"

  /// Both formats share these paths. The icon and notices depend on the
  /// version and icon declaration in the existing bundle. `true` marks a folder.
  private static let baseLayout: [String: Bool] = [
    "Contents": true,
    "Contents/Info.plist": false,
    "Contents/MacOS": true,
    "Contents/MacOS/\(executableName)": false,
    "Contents/_CodeSignature": true,
    "Contents/_CodeSignature/CodeResources": false,
  ]

  let fileName: String
  private let identity: LauncherIdentity
  private let name: String
  private let program: Data
  private let iconPNG: Data?
  private let notices: [LauncherNotice]
  private let digest: String

  init(identity: LauncherIdentity, executable: URL, label: String, iconPNG: Data?) throws {
    self.identity = identity
    self.iconPNG = iconPNG
    name = LauncherName.display(label)
    fileName = LauncherName.file(name)
    program = try Self.readProgram(executable)
    notices = try LauncherNotice.load()

    var hash = SHA256()
    let inputs =
      [
        Data(Self.format.utf8), Data(identity.package.utf8), Data(identity.activity.utf8),
        Data(name.utf8), program, iconPNG ?? Data(),
      ] + notices.flatMap { [Data($0.path.utf8), $0.data] }
    for input in inputs {
      // The length keeps neighbouring inputs from running into each other.
      hash.update(data: Data("\(input.count):".utf8))
      hash.update(data: input)
    }
    digest = hash.finalize().hex
  }

  /// Whether `url` is a launcher for this identity that is safe to replace:
  /// a real folder holding nothing but generated files and Finder's metadata.
  func owns(_ url: URL) throws -> Bool {
    guard let info = try Self.info(of: url),
      info["CFBundleIdentifier"] as? String == identity.bundleIdentifier,
      info["CFBundleExecutable"] as? String == Self.executableName,
      info["CFBundlePackageType"] as? String == "APPL",
      info["PlayerPackage"] as? String == identity.package,
      info["PlayerActivity"] as? String == identity.activity,
      info["PlayerLabel"] is String,
      let recorded = info["PlayerContentDigest"] as? String,
      recorded.utf8.count == digest.utf8.count, recorded.allSatisfy(\.isHexDigit),
      let version = info["CFBundleVersion"] as? String,
      version == "1" || version == Self.format
    else { return false }

    var layout = Self.baseLayout
    if version == Self.format {
      layout["Contents/Resources"] = true
      layout["Contents/Resources/AvoPackages"] = true
      for notice in notices { layout["Contents/Resources/\(notice.path)"] = false }
    }
    if let icon = info["CFBundleIconFile"] {
      guard icon as? String == "AppIcon" else { return false }
      layout["Contents/Resources"] = true
      layout["Contents/Resources/AppIcon.icns"] = false
    }
    for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
      guard let kind = try FileStatus(url.appending(path: path))?.kind else { return false }
      if kind == S_IFREG, (path as NSString).lastPathComponent == ".DS_Store" { continue }
      guard let isFolder = layout.removeValue(forKey: path),
        kind == (isFolder ? S_IFDIR : S_IFREG)
      else {
        return false
      }
    }
    // Version 1 never wrote notices. Only migrate an intact, signed original.
    if version == "1" { return try layout.isEmpty && CodeSignature.verify(url).succeeded }
    return true
  }

  /// Whether an owned bundle was built from these inputs and is still intact.
  func isCurrent(_ url: URL) throws -> Bool {
    guard let info = try Self.info(of: url),
      info["CFBundleVersion"] as? String == Self.format,
      info["PlayerContentDigest"] as? String == digest
    else { return false }
    for notice in notices {
      let file = url.appending(path: "Contents/Resources/\(notice.path)")
      guard (try? Data(contentsOf: file)) == notice.data else { return false }
    }
    return try CodeSignature.verify(url).succeeded
  }

  /// Writes, signs and verifies the bundle at `url`, which must not exist.
  func write(to url: URL) throws {
    let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
    let programs = contents.appending(path: "MacOS", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)

    let binary = programs.appending(path: Self.executableName)
    try program.write(to: binary, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

    let resources = contents.appending(path: "Resources", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: resources.appending(path: "AvoPackages"), withIntermediateDirectories: true)
    for notice in notices {
      try notice.data.write(
        to: resources.appending(path: notice.path), options: .withoutOverwriting)
    }

    var info: [String: Any] = [
      "CFBundleDevelopmentRegion": "en",
      "CFBundleDisplayName": name,
      "CFBundleExecutable": Self.executableName,
      "CFBundleIdentifier": identity.bundleIdentifier,
      "CFBundleInfoDictionaryVersion": "6.0",
      "CFBundleName": name,
      "CFBundlePackageType": "APPL",
      "CFBundleShortVersionString": "1.0",
      "CFBundleVersion": Self.format,
      "LSMinimumSystemVersion": "15.0",
      "NSHighResolutionCapable": true,
      "NSPrincipalClass": "NSApplication",
      "PlayerActivity": identity.activity,
      "PlayerContentDigest": digest,
      "PlayerLabel": name,
      "PlayerPackage": identity.package,
    ]
    if let iconPNG {
      try LauncherIcon.icns(fromPNG: iconPNG).write(to: resources.appending(path: "AppIcon.icns"))
      info["CFBundleIconFile"] = "AppIcon"
    }
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      .write(to: contents.appending(path: "Info.plist"))

    try CodeSignature.signAdHoc(url)
  }

  private static func info(of url: URL) throws -> [String: Any]? {
    let contents = url.appending(path: "Contents")
    let plist = contents.appending(path: "Info.plist")
    guard try FileStatus(url)?.kind == S_IFDIR, try FileStatus(contents)?.kind == S_IFDIR,
      try FileStatus(plist)?.kind == S_IFREG, let data = try? Data(contentsOf: plist)
    else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  }

  private static func readProgram(_ url: URL) throws -> Data {
    guard try FileStatus(url)?.kind == S_IFREG else {
      throw AppLauncherError.invalidExecutable(url)
    }
    let data = try Data(contentsOf: url)
    // 64-bit Mach-O, thin or universal, as the bytes appear in the file.
    let magics: [[UInt8]] = [
      [0xcf, 0xfa, 0xed, 0xfe], [0xca, 0xfe, 0xba, 0xbe], [0xca, 0xfe, 0xba, 0xbf],
    ]
    guard magics.contains(where: { data.starts(with: $0) }) else {
      throw AppLauncherError.invalidExecutable(url)
    }
    return data
  }
}

/// What `lstat` reports, so a symbolic link is seen as a link.
struct FileStatus {
  let kind: mode_t

  /// Returns nil if nothing is at `url`.
  init?(_ url: URL) throws {
    var status = stat()
    guard lstat(url.path, &status) == 0 else {
      if errno == ENOENT { return nil }
      throw AppLauncherError.system("lstat", errno)
    }
    kind = status.st_mode & S_IFMT
  }
}

extension Digest {
  var hex: String {
    map { byte in (byte < 16 ? "0" : "") + String(byte, radix: 16) }.joined()
  }
}
