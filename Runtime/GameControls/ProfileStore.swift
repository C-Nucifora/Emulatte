import Foundation

/// Why the store refused a request. Problems inside a file are `ProfileError`.
public enum ProfileStoreError: Error, Equatable, LocalizedError {
  case badPackage(String)
  /// There is no profile for the package.
  case missing(String)
  case alreadyExists(String)

  public var errorDescription: String? {
    switch self {
    case .badPackage(let package): "\"\(package)\" is not an Android package name."
    case .missing(let package): "There is no game controls profile for \(package)."
    case .alreadyExists(let package): "\(package) already has a game controls profile."
    }
  }
}

/// Where a profile came from.
public enum ProfileOrigin: Equatable, Sendable {
  case user
  case preset
}

public struct ResolvedProfile: Equatable, Sendable {
  public var profile: ControlProfile
  public var origin: ProfileOrigin

  public init(profile: ControlProfile, origin: ProfileOrigin) {
    self.profile = profile
    self.origin = origin
  }
}

/// One profile for each Android package, saved as `<package>.json` in a folder
/// the caller picks.
///
/// The files are what `ControlProfile.fileData()` writes, so an exported file
/// and a saved one are the same. A Mac volume that ignores letter case also
/// ignores it for package names.
public struct ProfileStore: Sendable {
  public let folder: URL
  private let bundled: [String: ControlProfile]

  /// `bundled` holds the profiles the app ships for particular packages.
  public init(folder: URL, bundled: [String: ControlProfile] = ControlPresets.bundled) {
    self.folder = folder
    self.bundled = bundled
  }

  /// The packages that have a saved profile, sorted. A damaged file is listed
  /// too, and fails when it is loaded.
  public func packages() throws -> [String] {
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    } catch CocoaError.fileReadNoSuchFile {
      return []
    }
    return names.compactMap { name in
      guard name.hasSuffix(".json") else { return nil }
      let package = String(name.dropLast(5))
      return Self.isPackageName(package) ? package : nil
    }.sorted()
  }

  /// The saved profile, or nil when the package has none. A file that cannot
  /// be read throws, so that nothing treats it as absent.
  public func userProfile(for package: String) throws -> ControlProfile? {
    let url = try file(for: package)
    do {
      return try Self.read(from: url)
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    }
  }

  /// The saved profile, else the bundled one, else nil.
  public func profile(for package: String) throws -> ResolvedProfile? {
    if let profile = try userProfile(for: package) {
      return ResolvedProfile(profile: profile, origin: .user)
    }
    return bundled[package].map { ResolvedProfile(profile: $0, origin: .preset) }
  }

  /// Replaces the saved profile in one step. A file from a newer version of the
  /// app is left alone.
  public func save(_ profile: ControlProfile, for package: String) throws {
    let url = try file(for: package)
    let data = try profile.fileData()
    do {
      _ = try Self.read(from: url)
    } catch ProfileError.unsupportedVersion(let version)
      where version > ControlProfile.currentVersion
    {
      throw ProfileError.unsupportedVersion(version)
    } catch {
      // Missing or damaged. Saving is how the user repairs it.
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
  }

  /// Removes the saved profile, whatever is in it. Returns false when there was
  /// none.
  @discardableResult
  public func delete(for package: String) throws -> Bool {
    do {
      try FileManager.default.removeItem(at: try file(for: package))
      return true
    } catch CocoaError.fileNoSuchFile {
      return false
    }
  }

  /// Gives `other` a copy of the profile `package` uses now.
  public func duplicate(from package: String, to other: String, replacing: Bool = false) throws {
    guard let source = try profile(for: package) else { throw ProfileStoreError.missing(package) }
    let target = try file(for: other)
    if !replacing, FileManager.default.fileExists(atPath: target.path) {
      throw ProfileStoreError.alreadyExists(other)
    }
    try save(source.profile, for: other)
  }

  /// Validates a profile file and saves it for the package, replacing the old one.
  @discardableResult
  public func importProfile(from url: URL, for package: String) throws -> ControlProfile {
    let profile = try Self.read(from: url)
    try save(profile, for: package)
    return profile
  }

  /// Writes the profile the package uses now to one file.
  public func exportProfile(for package: String, to url: URL) throws {
    guard let resolved = try profile(for: package) else {
      throw ProfileStoreError.missing(package)
    }
    try Self.write(resolved.profile, to: url)
  }

  /// Reads and validates one profile file.
  public static func read(from url: URL) throws -> ControlProfile {
    try ControlProfile.load(from: Data(contentsOf: url))
  }

  /// Writes one profile file in one step.
  public static func write(_ profile: ControlProfile, to url: URL) throws {
    try profile.fileData().write(to: url, options: .atomic)
  }

  /// Letters, digits, underscores and dots. That keeps a name from leaving the
  /// folder or hiding in it.
  static func isPackageName(_ name: String) -> Bool {
    !name.isEmpty && !name.hasPrefix(".") && !name.contains("..")
      && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }
  }

  private func file(for package: String) throws -> URL {
    guard Self.isPackageName(package) else { throw ProfileStoreError.badPackage(package) }
    return folder.appending(path: "\(package).json", directoryHint: .notDirectory)
  }
}
