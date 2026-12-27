import Darwin
import Foundation
import RecordIO
import Security

/// The engine and renderer a packaged app carries, in the layout that
/// Tools/Release/package.sh writes. The paths are worked out at each launch and
/// never saved, because the app can move.
public struct BundledRuntime: Equatable, Sendable {
  public let app: URL
  /// The app's version. The engine has none of its own and ships with the app.
  public let version: String?
  public let rendererVersion: String?
  public let rendererBuild: String?

  public var engine: URL {
    app.appending(path: "Contents/Helpers/\(RuntimeConfiguration.standardEngineName)")
  }
  public var developerEngine: URL {
    app.appending(path: "Contents/Helpers/\(RuntimeConfiguration.developerEngineName)")
  }
  /// Only a development bundle without a release engine starts the developer one.
  /// A missing key never does that.
  var defaultEngine: URL { Self.isMissing(engine) ? developerEngine : engine }
  public var avbKey: URL? {
    let key = app.appending(path: "Contents/Resources/Emulatte.avbpubkey")
    // An unreadable key still counts, so the start checks it and says so.
    return Self.isMissing(key) ? nil : key
  }
  private static func isMissing(_ file: URL) -> Bool {
    var info = stat()
    return lstat(file.path, &info) != 0 && errno == ENOENT
  }
  public var renderer: URL {
    app.appending(path: "Contents/Resources/Renderer", directoryHint: .isDirectory)
  }
  var engineLicenses: URL {
    app.appending(path: "Contents/Resources/Licenses/Engine", directoryHint: .isDirectory)
  }

  /// Nil in a development build, which carries neither.
  public static let current = runningApp.flatMap { BundledRuntime(app: $0) }

  static var runningApp: URL? {
    let bundle = Bundle.main.bundleURL
    return bundle.pathExtension == "app" ? bundle : nil
  }

  static func info(in app: URL) -> [String: Any]? {
    let metadata = app.appending(path: "Contents/Info.plist")
    guard let bytes = try? RecordFile.read(metadata, limit: 1 << 20) else { return nil }
    return try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
  }

  /// Presence is enough here. A damaged engine or renderer fails the checks at
  /// start and doesn't quietly turn the app into a development build.
  public init?(app: URL) {
    var info = stat()
    guard lstat(app.appending(path: "Contents/Resources/Renderer").path, &info) == 0,
      lstat(app.appending(path: "Contents/Helpers/avo-vmm").path, &info) == 0
        || lstat(app.appending(path: "Contents/Helpers/avo-vmm-dev").path, &info) == 0
    else { return nil }
    self.app = app
    let plist = Self.info(in: app)
    let build = plist?["CFBundleVersion"] as? String
    version = (plist?["CFBundleShortVersionString"] as? String).map { short in
      build.map { "\(short) (\($0))" } ?? short
    }
    let file = app.appending(path: "Contents/Resources/Renderer/source.properties")
    let properties = try? RecordFile.read(file, limit: 1 << 20)
    let lines = (properties.flatMap { String(data: $0, encoding: .utf8) } ?? "")
      .split(whereSeparator: \.isNewline)
    func property(_ name: String) -> String? {
      lines.first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
    }
    rendererVersion = property("Pkg.Revision")
    rendererBuild = property("Pkg.BuildId")
  }
}

/// Who signed what. Tests stand in for a Developer ID build through this.
public protocol SignatureChecking: Sendable {
  /// The app's team when it is signed with Developer ID, otherwise nil.
  func appTeam() throws -> String?
  func isSigned(_ file: URL, byTeam team: String) -> Bool
}

extension SignatureChecking {
  /// False if the app can't check its own signature.
  public var isDevelopmentBuild: Bool {
    do { return try appTeam() == nil } catch { return false }
  }

  /// What the Runtime page says about the team check.
  public var teamStatus: String {
    do {
      guard let team = try appTeam() else {
        return
          "This copy of Emulatte isn't signed with Developer ID, so it skips the team check on the engine and renderer."
      }
      return "Before Android starts, Emulatte checks that its developer (team \(team)) signed the software that runs Android and displays its graphics."
    } catch {
      return error.localizedDescription
    }
  }
}

public struct SystemSignatures: SignatureChecking {
  private static let developerID =
    "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

  public init() {}

  public func appTeam() throws -> String? {
    let unreadable = PlayerError("Emulatte could not check its own signature. Open it again.")
    var running: SecCode?
    var requirement: SecRequirement?
    guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
      SecRequirementCreateWithString(Self.developerID as CFString, [], &requirement)
        == errSecSuccess
    else { throw unreadable }
    switch SecCodeCheckValidity(running, [], requirement) {
    case errSecSuccess: break
    case errSecCSReqFailed, errSecCSUnsigned: return nil
    default: throw unreadable
    }
    var code: SecStaticCode?
    var information: CFDictionary?
    guard SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
      SecCodeCopySigningInformation(
        code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
      let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    else { throw unreadable }
    return team
  }

  /// The identifier in the running code's signature, or nil if it can't be read.
  public func signingIdentifier() -> String? {
    var running: SecCode?
    var code: SecStaticCode?
    var information: CFDictionary?
    guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
      SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
      SecCodeCopySigningInformation(code, [], &information) == errSecSuccess
    else { return nil }
    return (information as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String
  }

  public func isSigned(_ file: URL, byTeam team: String) -> Bool {
    // The team goes into the requirement's text.
    guard !team.isEmpty, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
      return false
    }
    var code: SecStaticCode?
    var requirement: SecRequirement?
    let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
      SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess
    else { return false }
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
    return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
  }
}

/// Checks on what a start is about to run or load.
///
/// The engine runs as the app's child. macOS counts its microphone and local
/// network use as Emulatte's, and it reads and writes the Android disks. These
/// checks stop a start when a file isn't the one the app or its user meant. A
/// link in the bundle or the chosen folder must not lead to a library somewhere
/// else, where another program could replace it. In a Developer ID build, nothing
/// signed by anyone else may stand in for the engine or a library. They look at
/// the files before launch. What the loader maps later is for library validation
/// in the hardened engine to refuse.
enum RuntimeChecks {
  static let libraries = [
    "lib64/libgfxstream_backend.dylib", "lib64/vulkan/libvulkan.dylib",
    "lib64/vulkan/libMoltenVK.dylib",
  ]
  static let loaderManifest = "lib64/vulkan/MoltenVK_icd.json"
  static let layerManifest = "avo-layer/VkLayer_avo_native_astc.json"
  static let layerLibrary = "avo-layer/libVkLayer_avo_native_astc.dylib"

  static func engine(_ engine: URL, bundled: BundledRuntime?, isRelease: Bool) throws {
    let builtIn = bundled.map { samePath(engine, $0.engine) || samePath(engine, $0.developerEngine) } ?? false
    let failure = PlayerError(
      builtIn
        ? "The software that starts Android is damaged. Reinstall Emulatte."
        : isRelease
          ? RuntimeLabels.packaged.restore(RuntimeLabels.packaged.support)
          : "Choose a trusted, executable copy of avo-vmm or avo-vmm-dev.")
    guard engine.isFileURL,
      RuntimeConfiguration.acceptedEngineNames.contains(engine.lastPathComponent),
      FileManager.default.isExecutableFile(atPath: engine.path),
      try engine.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    else { throw failure }
    // The file itself is no link, but a folder on the way to it could be.
    if builtIn, let app = bundled?.app {
      guard let path = realPath(engine), isInside(path, [app]) else { throw failure }
    }
  }

  static func publicKey(_ key: URL, bundled: BundledRuntime?) throws -> Data {
    let builtIn = bundled?.avbKey.map { samePath(key, $0) } == true
    if builtIn, let bundled {
      guard let path = realPath(key), isInside(path, [bundled.app]) else {
        throw PlayerError(RuntimeLabels.cannotVerify)
      }
    }
    guard key.isFileURL, let data = try? RecordFile.read(key, limit: 1 << 20), !data.isEmpty else {
      throw PlayerError(
        builtIn ? RuntimeLabels.cannotVerify : "Choose a readable Android public key file in Android Runtime.")
    }
    return data
  }

  /// Returns the libraries the engine will load, with links resolved.
  static func renderer(_ folder: URL, bundled: BundledRuntime?) throws -> [URL] {
    let app = bundled?.app ?? BundledRuntime.runningApp
    let builtIn = bundled.map { samePath(folder, $0.renderer) } ?? false
    // The built-in folder must itself be in the app. A link in its place must not
    // widen what is allowed.
    let roots = builtIn ? [app] : [folder, app]
    _ = try file(loaderManifest, in: folder, roots: roots, builtIn: builtIn)
    return try libraries.map { try file($0, in: folder, roots: roots, builtIn: builtIn) }
  }

  /// The signed copy of the Vulkan layer that goes with the built-in engine.
  /// An engine you choose yourself writes and loads its own.
  static func layer(for engine: URL, bundled: BundledRuntime?) throws -> (
    folder: URL, library: URL
  )? {
    guard let bundled, samePath(engine, bundled.engine) || samePath(engine, bundled.developerEngine)
    else { return nil }
    let folder = bundled.renderer.appending(path: "avo-layer", directoryHint: .isDirectory)
    var info = stat()
    guard lstat(folder.path, &info) == 0 else { return nil }
    _ = try file(layerManifest, in: bundled.renderer, roots: [bundled.app], builtIn: true)
    let library = try file(layerLibrary, in: bundled.renderer, roots: [bundled.app], builtIn: true)
    return (folder, library)
  }

  static func signatures(_ files: [URL], signing: any SignatureChecking) throws {
    guard let team = try signing.appTeam() else { return }
    for file in files where !signing.isSigned(file, byTeam: team) {
      throw PlayerError(
        "\(file.lastPathComponent) isn’t signed by the developer who signed Emulatte (team \(team)). Reinstall Emulatte."
      )
    }
  }

  /// What the engine gets of the app's own environment. Any program can set that,
  /// for one launch or for every later one, and variables such as VK_ICD_FILENAMES
  /// choose what the engine loads.
  static func inheritedEnvironment(
    _ inherited: [String: String], isRelease: Bool
  ) -> [String: String] {
    let harmless: Set<String> = [
      "HOME", "LANG", "LC_ALL", "LC_CTYPE", "LOGNAME", "PATH", "SHELL", "TMPDIR", "TZ", "USER",
      "__CF_USER_TEXT_ENCODING",
    ]
    return isRelease ? inherited.filter { harmless.contains($0.key) } : inherited
  }

  static func engineEnvironment(
    _ inherited: [String: String], cache: URL, layers: URL?
  ) throws -> [String: String] {
    var environment = inherited
    environment["AVO_GPU_CACHE_DIR"] = cache.path
    if let layers {
      // The loader splits this list at colons. Finder shows one as a slash.
      guard !layers.path.contains(":") else {
        throw PlayerError(
          "Move Emulatte out of the folder with a slash in its name. Android graphics can’t start from that location."
        )
      }
      // The engine adds its own layer folder after these and the loader takes the
      // first match, so the signed folder has to lead.
      let others = environment["VK_ADD_LAYER_PATH"].flatMap { $0.isEmpty ? nil : $0 }
      environment["VK_ADD_LAYER_PATH"] = others.map { "\(layers.path):\($0)" } ?? layers.path
    }
    return environment
  }

  /// A readable, non-empty regular file that resolves to somewhere under a root.
  private static func file(
    _ name: String, in folder: URL, roots: [URL?], builtIn: Bool
  ) throws -> URL {
    let missing = PlayerError(
      builtIn
        ? "Emulatte can’t load the graphics file \(name). Reinstall Emulatte."
        : "The renderer folder is missing \(name).")
    guard let path = realPath(folder.appending(path: name)) else { throw missing }
    guard isInside(path, roots.compactMap { $0 }) else {
      throw PlayerError(
        builtIn
          ? "The graphics file \(name) links outside Emulatte. Reinstall Emulatte."
          : "\(name) in the renderer folder links to a file outside that folder and Emulatte.")
    }
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
      access(path, R_OK) == 0
    else { throw missing }
    return URL(filePath: path, directoryHint: .notDirectory)
  }

  private static func isInside(_ path: String, _ roots: [URL]) -> Bool {
    roots.contains { root in realPath(root).map { path.hasPrefix($0 + "/") } ?? false }
  }

  private static func realPath(_ url: URL) -> String? {
    guard let resolved = realpath(url.path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private static func samePath(_ first: URL, _ second: URL) -> Bool {
    first.standardizedFileURL.path == second.standardizedFileURL.path
  }
}
