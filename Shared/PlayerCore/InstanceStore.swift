import CryptoKit
import Darwin
import Foundation

public struct InstanceSelection: Codable, Equatable, Sendable {
  public let id: UUID
  public let dataSizeGiB: Int
  /// Identifies the image contents, whatever their path or dates.
  let digest: String
}

/// Keeps a private snapshot of each image set in the folder that holds its disks.
/// Hold SessionLock and call this off the main actor. An import reads every byte.
struct InstanceStore: Sendable {
  private struct Stamp: Codable, Equatable {
    let inode: UInt64
    let size: Int64
    let modified: [Int]
    /// Unlike the modification date, programs can't set this one back.
    let changed: [Int]

    init(_ info: stat) {
      inode = info.st_ino
      size = info.st_size
      modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
      changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }
  }

  private struct Manifest: Codable {
    struct Image: Codable {
      let name: String
      let sha256: String
      var stamp: Stamp
    }

    // Match the images first so an unreadable disk size can't hide an existing installation.
    struct ImageList: Decodable {
      let images: [Image]

      var digest: String {
        let list = images.map { "\($0.name)\0\($0.sha256)\n" }.joined()
        return InstanceStore.hex(SHA256.hash(data: Data(list.utf8)))
      }
    }

    let id: UUID
    let dataSizeGiB: Int
    var images: [Image]

    var digest: String { ImageList(images: images).digest }
    var selection: InstanceSelection {
      InstanceSelection(id: id, dataSizeGiB: dataSizeGiB, digest: digest)
    }
  }

  private struct File: ~Copyable {
    let descriptor: Int32
    let name: String

    init(_ url: URL, _ flags: Int32) throws {
      name = url.lastPathComponent
      descriptor = open(url.path, flags | O_CLOEXEC)
      guard descriptor >= 0 else { throw InstanceStore.failure("Could not open \(name).") }
    }

    init(_ name: String, in folder: borrowing File, _ flags: Int32 = O_RDONLY) throws {
      self.name = name
      // O_NONBLOCK stops a named pipe from hanging the import.
      descriptor = openat(
        folder.descriptor, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else {
        if errno == ELOOP { throw PlayerError("\(name) is a link. Use the original file.") }
        throw InstanceStore.failure("Could not open \(name).")
      }
    }

    deinit { close(descriptor) }

    func status() throws -> stat {
      var info = stat()
      guard fstat(descriptor, &info) == 0 else {
        throw InstanceStore.failure("Could not check \(name).")
      }
      return info
    }

    func privateFolder(_ name: String) throws -> File {
      let folder = try File(name, in: self, O_RDONLY | O_DIRECTORY)
      let info = try folder.status()
      guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
        throw PlayerError("\(name) is not private to this Mac account.")
      }
      return folder
    }

    func createPrivateFolder(_ name: String) throws -> File {
      guard mkdirat(descriptor, name, 0o700) == 0 else {
        throw InstanceStore.failure("Could not create \(name).")
      }
      return try privateFolder(name)
    }

    func imageStamp() throws -> Stamp {
      let info = try status()
      guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
        throw PlayerError("\(name) is empty or is not a regular file.")
      }
      return Stamp(info)
    }

    func sync() throws {
      guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else {
        throw InstanceStore.failure("Could not save \(name).")
      }
    }

    func forEachChunk(_ body: (UnsafeRawBufferPointer, off_t) throws -> Void) throws {
      let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 16 << 10)
      defer { buffer.deallocate() }
      var offset: off_t = 0
      while true {
        try Task.checkCancellation()
        let count = pread(descriptor, buffer.baseAddress, buffer.count, offset)
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw InstanceStore.failure("Could not read \(name).") }
        guard count > 0 else { return }
        try body(UnsafeRawBufferPointer(rebasing: buffer[..<count]), offset)
        offset += off_t(count)
      }
    }

    func sha256() throws -> String {
      var hash = SHA256()
      try forEachChunk { bytes, _ in hash.update(bufferPointer: bytes) }
      return InstanceStore.hex(hash.finalize())
    }
  }

  private let support: URL
  private var root: URL { support.appending(path: "Instances", directoryHint: .isDirectory) }
  private static let stagingPrefix = ".Import-"
  private static let stagingMarker = ".emulatte-import"
  private static let manifestName = "Manifest.json"

  init(support: URL) {
    self.support = support
  }

  static func validateDataSize(_ sizeGiB: Int) throws {
    guard sizeGiB > 0, sizeGiB <= Int.max >> 30 else {
      throw PlayerError("Choose a positive whole number of GiB that fits a 64-bit file size.")
    }
  }

  func directory(for selection: InstanceSelection) -> URL { directory(selection.id) }

  /// A selection reopens its own snapshot and ignores `source` and `dataSizeGiB`.
  /// Pass nil to import `source`, or to find the instance that already has its contents.
  func resolve(
    source: URL, names: [String], selection: InstanceSelection?, dataSizeGiB: Int
  ) throws -> InstanceSelection {
    let names = names.sorted()
    if selection == nil {
      try Self.validateDataSize(dataSizeGiB)
      try PlayerPaths.privateDirectory(support)
      try PlayerPaths.privateDirectory(root)
    }
    let base = try File(support, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    let instances = try base.privateFolder(root.lastPathComponent)
    if let selection {
      return try reopen(
        selection.id, in: instances, digest: selection.digest, names: names,
        expectedSizeGiB: selection.dataSizeGiB)
    }
    removeAbandonedImports(in: instances)

    let stagingName = Self.stagingPrefix + UUID().uuidString
    let folder = try instances.createPrivateFolder(stagingName)
    let marker = try File(Self.stagingMarker, in: folder, O_WRONLY | O_CREAT | O_EXCL)
    defer { try? removeImport(named: stagingName, in: instances) }
    try marker.sync()
    let original = try File(source, O_RDONLY | O_DIRECTORY)
    let snapshot = try folder.createPrivateFolder("Images")
    var stamps: [Stamp] = []
    for name in names { stamps.append(try Self.copy(name, from: original, to: snapshot)) }
    // A build that is still running could otherwise leave a mix of old and new images.
    for (name, stamp) in zip(names, stamps) {
      guard try File(name, in: original).imageStamp() == stamp else {
        throw PlayerError(
          "\(name) changed during the import. Wait for the build to finish and try again.")
      }
    }
    var recorded: [Manifest.Image] = []
    for name in names {
      let file = try File(name, in: snapshot)
      recorded.append(.init(name: name, sha256: try file.sha256(), stamp: try file.imageStamp()))
    }
    let manifest = Manifest(id: UUID(), dataSizeGiB: dataSizeGiB, images: recorded)
    if let existing = try instance(matching: manifest.digest, in: instances) {
      return try reopen(existing, in: instances, digest: manifest.digest, names: names)
    }
    try write(manifest, in: folder)
    try snapshot.sync()
    try Task.checkCancellation()
    guard renameatx_np(
      instances.descriptor, stagingName, instances.descriptor, manifest.id.uuidString,
      UInt32(RENAME_EXCL)) == 0
    else {
      throw Self.failure("Could not install the Android instance.")
    }
    unlinkat(folder.descriptor, Self.stagingMarker, 0)
    try instances.sync()
    return manifest.selection
  }

  private func directory(_ id: UUID) -> URL {
    root.appending(path: id.uuidString, directoryHint: .isDirectory)
  }

  /// Compares stamps on a normal launch. Moving to another Mac or restoring a
  /// backup changes them, so a mismatch falls back to the recorded SHA-256.
  private func reopen(
    _ id: UUID, in instances: borrowing File, digest: String, names: [String],
    expectedSizeGiB: Int? = nil
  ) throws -> InstanceSelection {
    let folder = directory(id)
    do {
      let instance = try instances.privateFolder(id.uuidString)
      var manifest = try readManifest(Manifest.self, in: instance)
      try Self.validateDataSize(manifest.dataSizeGiB)
      guard manifest.id == id, manifest.digest == digest, manifest.images.map(\.name) == names,
        expectedSizeGiB == nil || expectedSizeGiB == manifest.dataSizeGiB
      else {
        throw PlayerError("The manifest does not match this instance.")
      }
      let snapshot = try instance.privateFolder("Images")
      var restamped = false
      for index in manifest.images.indices {
        let image = manifest.images[index]
        let file = try File(image.name, in: snapshot)
        let stamp = try file.imageStamp()
        let info = try file.status()
        guard info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
          stamp.size == image.stamp.size
        else { throw PlayerError("\(image.name) has changed.") }
        guard stamp != image.stamp else { continue }
        guard try file.sha256() == image.sha256 else {
          throw PlayerError("\(image.name) has changed.")
        }
        manifest.images[index].stamp = stamp
        restamped = true
      }
      if restamped { try write(manifest, in: instance) }
      return manifest.selection
    } catch let error as CancellationError {
      throw error
    } catch {
      throw PlayerError(
        "This Android instance is missing or damaged. \(error.localizedDescription) Check \(folder.path)."
      )
    }
  }

  private func readManifest<T: Decodable>(_ type: T.Type, in folder: borrowing File) throws -> T {
    let file = try File(Self.manifestName, in: folder)
    _ = try file.imageStamp()
    var data = Data()
    try file.forEachChunk { bytes, _ in data.append(contentsOf: bytes) }
    guard let manifest = try? JSONDecoder().decode(type, from: data) else {
      throw PlayerError("The manifest is unreadable.")
    }
    return manifest
  }

  private func write(_ manifest: Manifest, in folder: borrowing File) throws {
    let partial = ".\(Self.manifestName).\(UUID().uuidString).partial"
    let file = try File(partial, in: folder, O_WRONLY | O_CREAT | O_EXCL)
    do {
      let output = FileHandle(fileDescriptor: file.descriptor, closeOnDealloc: false)
      try output.write(contentsOf: JSONEncoder().encode(manifest))
      try file.sync()
      guard renameat(folder.descriptor, partial, folder.descriptor, Self.manifestName) == 0 else {
        throw Self.failure("Could not save the manifest.")
      }
    } catch {
      unlinkat(folder.descriptor, partial, 0)
      throw error
    }
    try folder.sync()
  }

  /// Skips older or unreadable instances. One damaged folder must not block a new image.
  private func instance(matching digest: String, in instances: borrowing File) throws -> UUID? {
    for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
      guard let id = UUID(uuidString: name),
        let list = try? readManifest(Manifest.ImageList.self, in: instances.privateFolder(name)),
        list.digest == digest
      else { continue }
      return id
    }
    return nil
  }

  /// The session lock rules out another live import, so these came from a crash.
  private func removeAbandonedImports(in instances: borrowing File) {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for name in names { try? removeImport(named: name, in: instances) }
  }

  private func removeImport(named name: String, in instances: borrowing File) throws {
    guard name.hasPrefix(Self.stagingPrefix),
      UUID(uuidString: String(name.dropFirst(Self.stagingPrefix.count))) != nil
    else { return }
    let folder = try instances.privateFolder(name)
    let marker = try File(Self.stagingMarker, in: folder)
    let info = try marker.status()
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
      info.st_mode & 0o777 == 0o600, info.st_size == 0
    else { return }
    let staging = root.appending(path: name)
    let opened = try folder.status()
    var current = stat()
    guard lstat(staging.path, &current) == 0, current.st_mode & S_IFMT == S_IFDIR,
      current.st_dev == opened.st_dev, current.st_ino == opened.st_ino
    else { return }
    try FileManager.default.removeItem(at: staging)
  }

  /// Returns the original's stamp from before the copy.
  private static func copy(
    _ name: String, from original: borrowing File, to snapshot: borrowing File
  ) throws -> Stamp {
    try Task.checkCancellation()
    let source = try File(name, in: original)
    let stamp = try source.imageStamp()
    if fclonefileat(source.descriptor, snapshot.descriptor, name, 0) != 0 {
      guard errno == EXDEV || errno == ENOTSUP else { throw failure("Could not copy \(name).") }
      let target = try File(name, in: snapshot, O_WRONLY | O_CREAT | O_EXCL)
      guard ftruncate(target.descriptor, stamp.size) == 0 else {
        throw failure("Could not copy \(name).")
      }
      try source.forEachChunk { bytes, offset in
        // Leave holes for zeros. A raw userdata image is mostly empty.
        if bytes[0] == 0, memcmp(bytes.baseAddress!, bytes.baseAddress! + 1, bytes.count - 1) == 0 {
          return
        }
        var written = 0
        while written < bytes.count {
          let count = pwrite(
            target.descriptor, bytes.baseAddress! + written, bytes.count - written,
            offset + off_t(written))
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { throw failure("Could not copy \(name).") }
          written += count
        }
      }
    }
    // A clone keeps the original's Finder lock and mode. The engine clones this
    // file again for its writable disks, so both must be cleared here.
    let copied = try File(name, in: snapshot)
    let flags = try copied.status().st_flags
    let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
    guard flags & locks == 0 || fchflags(copied.descriptor, flags & ~locks) == 0,
      fchmod(copied.descriptor, 0o600) == 0
    else { throw failure("Could not make \(name) private.") }
    try copied.sync()
    return stamp
  }

  private static func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
  }

  private static func failure(_ message: String, code: Int32 = errno) -> PlayerError {
    PlayerError("\(message) \(String(cString: strerror(code))).")
  }
}
