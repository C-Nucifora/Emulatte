import Darwin
import FileLocks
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
/// and a saved one are the same. A leading tilde distinguishes names that
/// would otherwise coincide on a case-insensitive volume.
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
      let package = String(name.dropLast(5).drop(while: { $0 == "~" }))
      return Self.isPackageName(package) ? package : nil
    }.sorted()
  }

  /// The saved profile, or nil when the package has none. A file that cannot
  /// be read throws, so that nothing treats it as absent.
  public func userProfile(for package: String) throws -> ControlProfile? {
    try withFile(for: package, writing: false) { url, exists in
      exists ? try Self.read(from: url) : nil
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
    try save(profile, for: package, replacing: true)
  }

  private func save(_ profile: ControlProfile, for package: String, replacing: Bool) throws {
    let data = try profile.fileData()
    try withFile(for: package, writing: true, create: true) { url, exists in
      if exists {
        guard replacing else { throw ProfileStoreError.alreadyExists(package) }
        do {
          _ = try Self.read(from: url)
        } catch ProfileError.unsupportedVersion(let version)
          where version > ControlProfile.currentVersion
        {
          throw ProfileError.unsupportedVersion(version)
        } catch is ProfileError {
          // Saving can repair a damaged profile. Propagate filesystem errors.
        }
      }
      try data.write(to: url, options: .atomic)
    }
  }

  /// Removes the saved profile, whatever is in it. Returns false when there was
  /// none.
  @discardableResult
  public func delete(for package: String) throws -> Bool {
    try withFile(for: package, writing: true) { url, exists in
      guard exists else { return false }
      guard unlink(url.path) == 0 else { throw Self.systemError() }
      return true
    }
  }

  /// Gives `other` a copy of the profile `package` uses now.
  public func duplicate(from package: String, to other: String, replacing: Bool = false) throws {
    guard let source = try profile(for: package) else { throw ProfileStoreError.missing(package) }
    try save(source.profile, for: other, replacing: replacing)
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
    // A pipe would wait for a writer, and a device or a huge file would fill
    // memory. Ask about the open file, so that nothing can swap it meanwhile.
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw systemError() }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var status = stat()
    guard fstat(fd, &status) == 0 else { throw systemError() }
    guard status.st_mode & S_IFMT == S_IFREG, status.st_size <= ControlLimits.fileBytes else {
      throw ProfileError.tooLarge
    }
    let data = try file.read(upToCount: ControlLimits.fileBytes + 1) ?? Data()
    return try ControlProfile.load(from: data)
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

  // A launcher for another app can be saving at the same time. Keep name
  // selection and the operation on that name under the same folder lock.
  private func withFile<T>(
    for package: String, writing: Bool, create: Bool = false,
    _ body: (URL, Bool) throws -> T
  ) throws -> T {
    guard Self.isPackageName(package) else { throw ProfileStoreError.badPackage(package) }
    let files = FileManager.default
    if create { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
    let fd = LockFile.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    let original = package + ".json"
    if fd < 0 {
      guard !create, errno == ENOENT else { throw Self.systemError() }
      return try body(folder.appending(path: original, directoryHint: .notDirectory), false)
    }
    defer { close(fd) }
    guard flock(fd, writing ? LOCK_EX : LOCK_SH) == 0 else { throw Self.systemError() }
    let names = try files.contentsOfDirectory(atPath: folder.path)
    // Find an existing variant even if the first spelling was later deleted.
    if let name = names.first(where: { $0.drop(while: { $0 == "~" }) == original }) {
      return try body(folder.appending(path: name, directoryHint: .notDirectory), true)
    }
    let taken = Set(names.map { $0.lowercased() })
    var name = original
    while taken.contains(name.lowercased()) { name = "~" + name }
    return try body(folder.appending(path: name, directoryHint: .notDirectory), false)
  }

  private static func systemError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
}
