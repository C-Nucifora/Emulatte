import Foundation

#if canImport(Darwin)
  import Darwin
  import FileLocks
#else
  import Glibc
#endif

/// Why the store refused a request. Problems inside a file are `ProfileError`.
public enum ProfileStoreError: Error, Equatable, LocalizedError {
  case badPackage(String)
  /// There is no profile for the package.
  case missing(String)
  case alreadyExists(String)
  case changed
  case exportToProfile

  public var errorDescription: String? {
    switch self {
    case .badPackage(let package): "\"\(package)\" is not an Android package name."
    case .missing(let package): "There is no game controls profile for \(package)."
    case .alreadyExists(let package): "\(package) already has a game controls profile."
    case .exportToProfile:
      "Choose another folder. Emulatte reserves this filename for game controls or recovery."
    case .changed:
      "The saved controls changed. Export your edits to keep them, then close and reopen the editor."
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
  /// A file too large to decode might have a newer format. Preserve the
  /// original before writing, or refuse the replacement.
  package var recoverOversized: (@Sendable (URL, String, () throws -> Void) throws -> Bool)?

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
    try openProfile(for: package)?.profile
  }

  /// A draft can outlive the editor that opened it. Keep the file open so its
  /// inode cannot be reused after another launcher replaces it, even with
  /// identical contents. No folder lock is held while the user edits.
  package struct OpenedProfile: Sendable {
    package let profile: ControlProfile
    fileprivate let file: FileHandle

    fileprivate func matches(_ other: OpenedProfile) throws -> Bool {
      var first = stat()
      var second = stat()
      guard fstat(file.fileDescriptor, &first) == 0, fstat(other.file.fileDescriptor, &second) == 0
      else { throw ProfileStore.systemError() }
      return first.st_dev == second.st_dev && first.st_ino == second.st_ino
        && profile == other.profile
    }
  }

  package func openProfile(for package: String) throws -> OpenedProfile? {
    try withFile(for: package, writing: false) { url, exists in
      exists ? try Self.openProfile(at: url) : nil
    }
  }

  /// Only replace or remove the draft this editor read. A missing file leaves
  /// room for a new draft. An unreadable or newer draft must stay untouched.
  @discardableResult
  package func updateDraft(
    _ profile: ControlProfile?, for package: String, replacing opened: OpenedProfile?
  ) throws -> Bool {
    let data = try profile?.fileData()
    return try withFile(for: package, writing: true, create: data != nil) { url, exists in
      if exists {
        guard let opened, try opened.matches(Self.openProfile(at: url)) else { return false }
      }
      if let data {
        try data.write(to: url, options: .atomic)
      } else {
        guard exists else { return false }
        guard unlink(url.path) == 0 else { throw Self.systemError() }
      }
      return true
    }
  }

  /// The saved profile, else the bundled one, else nil.
  public func profile(for package: String) throws -> ResolvedProfile? {
    do { return try editorProfile(for: package) }
    catch let damage as Damage { throw damage.error }
  }

  package func editorProfile(for package: String) throws -> ResolvedProfile? {
    try withFile(for: package, writing: false) { url, exists in
      if exists { return ResolvedProfile(profile: try Self.inspect(at: url).profile, origin: .user) }
      return bundled[package].map { ResolvedProfile(profile: $0, origin: .preset) }
    }
  }

  /// Replaces the saved profile in one step. A file from a newer version of the
  /// app is left alone.
  public func save(_ profile: ControlProfile, for package: String) throws {
    try save(profile, for: package, replacing: true)
  }

  /// Identify a particular revision of an unopened file. A replacement
  /// can keep the same name, size and modification date as its predecessor.
  package struct FileVersion: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    fileprivate let size: off_t
    private let changedSeconds: Int
    private let changedNanos: Int
    private let modifiedSeconds: Int
    private let modifiedNanos: Int

    package init(_ info: stat) {
      device = info.st_dev
      inode = info.st_ino
      size = info.st_size
      #if canImport(Darwin)
        let changed = info.st_ctimespec
        let modified = info.st_mtimespec
      #else
        let changed = info.st_ctim
        let modified = info.st_mtim
      #endif
      changedSeconds = changed.tv_sec
      changedNanos = changed.tv_nsec
      modifiedSeconds = modified.tv_sec
      modifiedNanos = modified.tv_nsec
    }
  }

  /// A bundled preset can be visible even when the user's file is missing.
  package enum FileState: Equatable, Sendable {
    case missing
    case saved(ControlProfile)
    case damaged(Data)
    case oversized(FileVersion)
    case unavailable

    var needsRecovery: Bool {
      guard case .oversized(let file) = self else { return false }
      return file.size > ControlLimits.fileBytes
    }
  }

  /// Only an editor that saw this damage can authorize a repair.
  package struct Damage: LocalizedError {
    let error: ProfileError
    package let state: FileState
    package var errorDescription: String? { error.errorDescription }
  }

  package func save(
    _ profile: ControlProfile, for package: String, replacing: Bool,
    ifUnchangedFrom expected: FileState? = nil
  ) throws {
    let data = try profile.fileData()
    try withFile(for: package, writing: true, create: true) { url, exists in
      if exists {
        guard replacing else { throw ProfileStoreError.alreadyExists(package) }
        do {
          // Check the editor's copy under the same lock as the write.
          let current = try Self.inspect(at: url).profile
          if let expected, expected != .saved(current), current != profile {
            throw ProfileStoreError.changed
          }
        } catch let damage as Damage {
          if case .unsupportedVersion(let version) = damage.error,
            version > ControlProfile.currentVersion { throw damage.error }
          if let expected, expected != damage.state { throw ProfileStoreError.changed }
          if damage.state.needsRecovery {
            guard let recoverOversized,
              try recoverOversized(url, package, { try data.write(to: url, options: .atomic) })
            else { throw ProfileError.tooLarge }
            return
          }
        }
      } else if let expected, expected != .missing {
        throw ProfileStoreError.changed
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
    let drafts = folder.appending(path: "Drafts", directoryHint: .isDirectory)
    try Self.checkExport(to: url, outside: [folder, drafts])
    try Self.write(resolved.profile, to: url)
  }

  /// Export must not bypass the editor's save and draft checks. A backup
  /// with the suggested name is fine outside the managed folder.
  package static func checkExport(to url: URL, outside folders: [URL]) throws {
    let name = url.lastPathComponent.drop(while: { $0 == "~" }).lowercased()
    guard name.hasSuffix(".json"), Self.isPackageName(String(name.dropLast(5))) else { return }
    try checkExportFolder(of: url, outside: folders)
  }

  package static func checkExportFolder(of url: URL, outside folders: [URL]) throws {
    var destination = stat()
    guard stat(url.deletingLastPathComponent().path, &destination) == 0 else {
      throw Self.systemError()
    }
    for folder in folders {
      var storage = stat()
      guard stat(folder.path, &storage) == 0 else {
        // Missing folders, broken links and non-directories cannot be the
        // destination directory we just checked. Keep external backups usable.
        if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { continue }
        throw Self.systemError()
      }
      // Another game may make its first save between this check and the write.
      if storage.st_dev == destination.st_dev, storage.st_ino == destination.st_ino {
        throw ProfileStoreError.exportToProfile
      }
    }
  }

  /// Reads and validates one profile file.
  public static func read(from url: URL) throws -> ControlProfile {
    try openProfile(at: url).profile
  }

  static func openProfile(at url: URL, matching version: FileVersion? = nil) throws -> OpenedProfile {
    do { return try inspect(at: url, matching: version) }
    catch let damage as Damage { throw damage.error }
  }

  private static func inspect(at url: URL, matching version: FileVersion? = nil) throws -> OpenedProfile {
    // A pipe would wait for a writer, and a device or a huge file would fill
    // memory. Ask about the open file, so that nothing can swap it meanwhile.
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw systemError() }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var status = stat()
    guard fstat(fd, &status) == 0 else { throw systemError() }
    if let version, version != FileVersion(status) { throw CocoaError(.fileReadNoSuchFile) }
    guard status.st_mode & S_IFMT == S_IFREG, status.st_size <= ControlLimits.fileBytes else {
      // Do not read an oversized file or a device just to identify it.
      throw Damage(error: .tooLarge, state: .oversized(FileVersion(status)))
    }
    let data = try file.read(upToCount: ControlLimits.fileBytes + 1) ?? Data()
    if let version {
      guard fstat(fd, &status) == 0 else { throw systemError() }
      guard version == FileVersion(status) else { throw CocoaError(.fileReadNoSuchFile) }
    }
    // The file grew after fstat. It no longer matches the metadata we read.
    guard data.count <= ControlLimits.fileBytes else { throw ProfileError.tooLarge }
    do { return OpenedProfile(profile: try ControlProfile.load(from: data), file: file) }
    catch ProfileError.tooDeep { throw ProfileError.tooDeep }
    catch { throw Damage(error: error, state: .damaged(data)) }
  }

  /// Writes one profile file in one step.
  public static func write(_ profile: ControlProfile, to url: URL) throws {
    try profile.fileData().write(to: url, options: .atomic)
  }

  /// Letters, digits, underscores and dots. That keeps a name from leaving the
  /// folder or hiding in it.
  package static func isPackageName(_ name: String) -> Bool {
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
    #if canImport(Darwin)
      let fd = LockFile.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    #else
      let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    #endif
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
