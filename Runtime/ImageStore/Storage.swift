import CryptoKit
import Darwin
import FileLocks
import Foundation
import RecordIO

/// Call it right after the system call that failed.
private func writeFailure() -> ImageStoreError {
  FullDisk.isCause(errno) ? .diskFull : .storage
}

/// Writers check `synchronize()` before returning success. Deferred close is best effort.
func openPartial(_ name: String, in folder: Int32) throws -> FileHandle {
  let fd = openat(folder, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw writeFailure() }
  let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
  else { throw ImageStoreError.storage }
  return handle
}

extension FileHandle {
  // Foundation can keep each read alive until the worker drains its pool.
  // Verification and decoding can run for several GiB without yielding.
  func readImageBytes(upToCount count: Int) throws -> Data? {
    try autoreleasepool { try read(upToCount: count) }
  }
}

func matches(
  _ input: FileHandle, size: Int, digest: String, progress: (Int) -> Void = { _ in }
) throws -> Bool {
  guard try input.seekToEnd() == size else { return false }
  try input.seek(toOffset: 0)
  var hash = SHA256()
  var count = 0
  while let bytes = try input.readImageBytes(upToCount: bufferSize) {
    try Task.checkCancellation()
    hash.update(data: bytes)
    count += bytes.count
    progress(count)
  }
  return count == size && hash.finalize().hex == digest
}

// A chunk can fail in the cache, during transfer or on decode. All three
// checks share one replacement per digest for the whole installation.
struct ChunkReplacements {
  private var requested = Set<String>()

  mutating func discard(
    _ chunk: Manifest.Chunk, in folders: InstallFolders, after failure: ImageStoreError
  ) throws {
    try folders.removeChunk(chunk)
    guard requested.insert(chunk.digest).inserted else { throw failure }
  }
}

/// All writes are relative to directories opened under the installation lock.
/// A Finder move can change the path without releasing that lock.
struct InstallFolders: Sendable {
  private let storage: Storage
  private let rootFD: Int32
  private let stage: FileHandle
  let cache: FileHandle
  private let previous: FileHandle?

  init(_ storage: Storage, rootFD: Int32) throws {
    self.storage = storage
    self.rootFD = rootFD
    guard Self.stillAtPath(rootFD, storage.root) else { throw ImageStoreError.destinationChanged }
    // Keep even a damaged entry open. Repair may remove it, but must never
    // remove a different file that appeared during the download.
    let fd = openat(
      rootFD, ImageFiles.Folder.current.rawValue, O_EVTONLY | O_SYMLINK | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 || errno == ENOENT else { throw ImageStoreError.storage }
    previous = fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true)

    func prepare(_ folder: ImageFiles.Folder) throws -> FileHandle {
      let name = folder.rawValue
      try Self.removePlanted(name, in: rootFD, unless: S_IFDIR)
      guard mkdirat(rootFD, name, 0o700) == 0 || errno == EEXIST
      else { throw writeFailure() }
      let fd = openat(rootFD, name, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw ImageStoreError.storage }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      let entries = try Self.entries(in: handle, for: folder)
      if folder == .stage {
        for entry in entries { try Self.remove(entry, in: fd) }
      }
      return handle
    }
    stage = try prepare(.stage)
    cache = try prepare(.cache)
  }

  // A retry may find a different directory at an old name. Check all its
  // entries before removing any, and never descend into another directory.
  private static func entries(in folder: FileHandle, for kind: ImageFiles.Folder) throws -> [String] {
    var info = stat()
    guard fstat(folder.fileDescriptor, &info) == 0 else { throw ImageStoreError.storage }
    guard info.st_mode & S_IFMT == S_IFDIR else {
      try checkUnexpectedFile(info)
      return []
    }
    let fd = openat(folder.fileDescriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw ImageStoreError.storage }
    guard let stream = fdopendir(fd) else {
      close(fd)
      throw ImageStoreError.storage
    }
    defer { closedir(stream) }
    var names = [String]()
    while true {
      errno = 0
      guard let item = readdir(stream) else {
        guard errno == 0 else { throw ImageStoreError.storage }
        return names
      }
      let length = Int(item.pointee.d_namlen)
      let name = withUnsafeBytes(of: &item.pointee.d_name) {
        String(validating: $0.prefix(length), as: UTF8.self)
      }
      if name == "." || name == ".." { continue }
      if name == ".DS_Store" { continue }
      guard let name, kind.owns(name) else { throw ImageStoreError.destinationChanged }
      names.append(name)
    }
  }

  // A link or pipe can be unlinked without destroying a file's contents.
  // A regular file in place of a folder may be the only copy.
  private static func checkUnexpectedFile(_ info: stat) throws {
    if info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 {
      throw ImageStoreError.destinationChanged
    }
  }

  private static func stillAtPath(_ fd: Int32, _ url: URL) -> Bool {
    var held = stat(), current = stat()
    return fstat(fd, &held) == 0 && lstat(url.path, &current) == 0
      && held.st_dev == current.st_dev && held.st_ino == current.st_ino
  }

  func check(published: Bool = false) throws {
    guard Self.stillAtPath(rootFD, storage.root),
      Self.stillAtPath(stage.fileDescriptor, published ? storage.current : storage.stage),
      published || Self.stillAtPath(cache.fileDescriptor, storage.cache)
    else { throw ImageStoreError.destinationChanged }
  }

  func cleanUp(published: Bool) {
    func remove(_ name: ImageFiles.Folder, matching folder: FileHandle?) {
      guard let folder, Self.stillAtPath(rootFD, storage.root),
        Self.stillAtPath(folder.fileDescriptor, name.url(in: storage.root)),
        let entries = try? Self.entries(in: folder, for: name) else { return }
      for entry in entries { try? Self.remove(entry, in: folder.fileDescriptor) }
      guard Self.stillAtPath(folder.fileDescriptor, name.url(in: storage.root)) else { return }
      try? Self.remove(name.rawValue, in: rootFD)
    }
    remove(.stage, matching: published ? previous : stage)
    if published { remove(.cache, matching: cache) }
  }

  private static func remove(_ name: String, in folder: Int32) throws {
    var info = stat()
    guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return }
      throw ImageStoreError.storage
    }
    let flags = info.st_mode & S_IFMT == S_IFDIR ? AT_REMOVEDIR : 0
    guard unlinkat(folder, name, flags) == 0 || errno == ENOENT else {
      throw errno == ENOTEMPTY ? ImageStoreError.destinationChanged : writeFailure()
    }
  }

  /// Discard a wrong file type from an earlier run without following links.
  private static func removePlanted(_ name: String, in folder: Int32, unless type: mode_t) throws {
    var info = stat()
    guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return }
      throw ImageStoreError.storage
    }
    if info.st_mode & S_IFMT != type || (type == S_IFREG && info.st_nlink != 1) {
      if type == S_IFDIR { try checkUnexpectedFile(info) }
      try remove(name, in: folder)
    }
  }

  fileprivate func removeChunk(_ chunk: Manifest.Chunk) throws {
    try check()
    let name = storage.chunkURL(chunk).lastPathComponent
    try Self.remove(name, in: cache.fileDescriptor)
    try Self.remove(name + ".part", in: cache.fileDescriptor)
  }
}

struct Storage {
  // A manifest and signature at their size limits need 22.4 million bytes as base64.
  static let maxRecord = 24 << 20

  let root: URL
  var stage: URL { ImageFiles.Folder.stage.url(in: root) }
  var current: URL { ImageFiles.Folder.current.url(in: root) }
  var cache: URL { ImageFiles.Folder.cache.url(in: root) }

  func chunkURL(_ chunk: Manifest.Chunk) -> URL {
    cache.appending(path: chunk.digest + ".xz")
  }

  func lock() throws -> Int32 {
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = LockFile.open(root.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw ImageStoreError.storage }
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      let code = errno
      if code == EINTR { continue }
      close(fd)
      throw code == EWOULDBLOCK ? ImageStoreError.busy : ImageStoreError.storage
    }
    return fd
  }

  func unlock(_ fd: Int32) {
    // A new process never gets this descriptor, but a duplicate made here would
    // outlive close(). This releases the lock whoever else has the file open.
    while flock(fd, LOCK_UN) != 0 && errno == EINTR {}
    close(fd)
  }

  func installed(
    keys: [P256.Signing.PublicKey], verifyingSystemImagesFor appVersion: String? = nil
  ) throws -> Manifest? {
    var info = stat()
    if lstat(current.path, &info) != 0 {
      if errno == ENOENT { return nil }
      throw ImageStoreError.storage
    }
    guard info.st_mode & S_IFMT == S_IFDIR else { throw ImageStoreError.untrustedRecord }
    let url = current.appending(path: ImageFiles.record)
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size <= Self.maxRecord
    else { throw ImageStoreError.untrustedRecord }
    guard let bytes = try? RecordFile.read(url, limit: Self.maxRecord),
      let record = try? CheckedJSON(bytes, bytes: Self.maxRecord).decode(InstalledRecord.self)
    else { throw ImageStoreError.untrustedRecord }
    let manifest: Manifest
    do {
      manifest = try Manifest(
        bytes: record.manifest, signature: record.signature, keys: keys, appVersion: appVersion
      )
    } catch let error as ImageStoreError {
      if case .updateRequired = error { throw error }
      throw ImageStoreError.untrustedRecord
    }
    if appVersion != nil {
      // The engine creates the data disks. Only the eight system images
      // in this package will be copied into the instance.
      for image in manifest.images where image.name != "userdata.img" {
        let url = current.appending(path: image.name)
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_nlink == 1, info.st_size == image.size
        else { throw ImageStoreError.imageMismatch(image.name) }
        try verify(image, at: url)
      }
    }
    return manifest
  }

  /// Use the nearest existing ancestor when setup hasn't made the store yet.
  func preview(_ manifest: Manifest, replacing old: Manifest?) throws -> ImagePreview {
    var folder = root
    var volume = statfs()
    while statfs(folder.path, &volume) != 0 {
      guard errno == ENOENT else { throw ImageStoreError.storage }
      let parent = folder.deletingLastPathComponent()
      guard parent.path != folder.path else { throw ImageStoreError.storage }
      folder = parent
    }
    guard volume.f_bsize > 0 else { throw ImageStoreError.storage }
    let all = try chunks(for: manifest.images)
    let full = all.reduce(0) { $0 + $1.compressedSize }
    let space = try requiredSpace(
      images: manifest.images, missing: all, record: manifest.record.encoded(),
      block: Int(volume.f_bsize))
    var download = full
    let apfs = withUnsafeBytes(of: volume.f_fstypename) { $0.starts(with: "apfs\0".utf8) }
    if apfs, let old {
      let writes = manifest.images.compactMap { image -> Manifest.Image? in
        guard let previous = old.images.first(where: { $0.name == image.name }),
          previous.size == image.size, eligibleForClone(previous)
        else { return image }
        if previous.digest == image.digest { return nil }
        return image.changes(from: previous) ?? image
      }
      // A retained chunk can still be needed at another offset or in another image.
      download = try chunks(for: writes).reduce(0) { $0 + $1.compressedSize }
    }
    return ImagePreview(
      release: manifest.release, downloadBytes: download, fullDownloadBytes: full,
      cleanInstallBytes: space)
  }

  private func eligibleForClone(_ image: Manifest.Image) -> Bool {
    var folder = stat()
    var file = stat()
    return lstat(root.path, &folder) == 0 && folder.st_mode & S_IFMT == S_IFDIR
      && lstat(current.path, &file) == 0 && file.st_mode & S_IFMT == S_IFDIR
      && lstat(current.appending(path: image.name).path, &file) == 0
      && file.st_mode & S_IFMT == S_IFREG && file.st_dev == folder.st_dev
      && file.st_nlink == 1 && file.st_size == image.size
      && file.st_mode & S_IRUSR != 0 && file.st_mode & S_IWUSR != 0
  }

  fileprivate func chunks(for images: [Manifest.Image]) throws -> [Manifest.Chunk] {
    var seen = Set<String>()
    var chunks = [Manifest.Chunk]()
    for image in images {
      for case .data(let chunk) in image.extents where seen.insert(chunk.digest).inserted {
        try Task.checkCancellation()
        chunks.append(chunk)
      }
    }
    return chunks
  }

  func checkSpace(
    images: [Manifest.Image], missing: [Manifest.Chunk], record: Data, available: Int
  ) throws {
    var info = statfs()
    guard statfs(root.path, &info) == 0, info.f_bsize > 0 else { throw ImageStoreError.storage }
    let required = requiredSpace(
      images: images, missing: missing, record: record, block: Int(info.f_bsize)
    ) { chunk in
      var part = stat()
      let path = chunkURL(chunk).appendingPathExtension("part").path
      return lstat(path, &part) == 0 ? Int(part.st_blocks) * 512 : 0
    }
    guard available >= required else {
      throw ImageStoreError.insufficientSpace(required: required, available: available)
    }
  }

  private func requiredSpace(
    images: [Manifest.Image], missing: [Manifest.Chunk], record: Data, block: Int,
    saved: (Manifest.Chunk) -> Int = { _ in 0 }
  ) -> Int {
    func allocated(_ bytes: Int) -> Int { ((bytes + block - 1) / block) * block }
    var required = allocated(record.count)
    for chunk in missing {
      required += max(0, allocated(chunk.compressedSize) - saved(chunk))
    }
    for image in images {
      var offset = 0
      var end = 0
      for extent in image.extents {
        switch extent {
        case .hole(let size), .retained(let size): offset += size
        case .data(let chunk):
          let start = max(end, offset / block * block)
          offset += chunk.size
          end = allocated(offset)
          required += end - start
        }
      }
    }
    return required
  }

  private func verify(_ image: Manifest.Image, at url: URL, progress: (Int) -> Void = { _ in }) throws {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    guard try matches(file, size: image.size, digest: image.digest, progress: progress)
    else { throw ImageStoreError.imageMismatch(image.name) }
  }
}

extension InstallFolders {
  private func readFile(_ name: String, in folder: FileHandle) throws -> FileHandle? {
    let fd = openat(folder.fileDescriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
      if errno == ENOENT { return nil }
      throw ImageStoreError.storage
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  /// Return only the writes needed in Staging, or nil if the file is complete.
  func plan(
    _ image: Manifest.Image, replacing previous: Manifest.Image?, progress: (Int) -> Void
  ) throws -> Manifest.Image? {
    let expected: Manifest.Image
    let writes: Manifest.Image?
    if let previous, previous.digest != image.digest {
      guard let changes = image.changes(from: previous) else { return image }
      expected = previous
      writes = changes
    } else {
      // Without a trusted record we can only reuse an entire matching image.
      expected = image
      writes = nil
    }

    // The engine requires a single link, even if a crash leaves both folders
    // on disk. Verify an independent clone before relying on any of its bytes.
    guard let folder = self.previous else { return image }
    let source = openat(
      folder.fileDescriptor, image.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard source >= 0 else { return image }
    defer { close(source) }
    var info = stat()
    guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_size == expected.size, info.st_mode & S_IWUSR != 0,
      fclonefileat(source, stage.fileDescriptor, image.name, 0) == 0
    else { return image }
    do {
      try verify(expected, progress: progress)
      return writes
    } catch {
      // An unreadable clone is no more useful than a damaged one.
      try Task.checkCancellation()
      try Self.remove(image.name, in: stage.fileDescriptor)
      return image
    }
  }

  func missing(for images: [Manifest.Image], replacements: inout ChunkReplacements) throws
    -> [Manifest.Chunk]
  {
    try storage.chunks(for: images).filter { chunk in
      try Task.checkCancellation()
      let name = storage.chunkURL(chunk).lastPathComponent
      try Self.removePlanted(name, in: cache.fileDescriptor, unless: S_IFREG)
      try Self.removePlanted(name + ".part", in: cache.fileDescriptor, unless: S_IFREG)
      if let file = try readFile(name, in: cache) {
        if try matches(file, size: chunk.compressedSize, digest: chunk.digest) { return false }
        try replacements.discard(chunk, in: self, after: .damagedChunk)
      }
      return true
    }
  }

  func download(
    _ chunk: Manifest.Chunk, using downloader: Downloader, replacements: inout ChunkReplacements,
    progress: (Int) -> Void
  ) async throws {
    while true {
      do {
        try await downloader.download(chunk, to: storage.chunkURL(chunk), in: self, progress: progress)
        return
      } catch ImageStoreError.damagedChunk {
        try replacements.discard(chunk, in: self, after: .damagedChunk)
      }
    }
  }

  func assemble(
    _ image: Manifest.Image, downloader: Downloader, replacements: inout ChunkReplacements,
    progress: (Int) -> Void
  ) async throws {
    let output = try openPartial(image.name, in: stage.fileDescriptor)
    defer { try? output.close() }
    var offset = 0
    for extent in image.extents {
      try Task.checkCancellation()
      switch extent {
      case .hole(let size), .retained(let size):
        offset += size
        try output.seek(toOffset: UInt64(offset))
      case .data(let chunk):
        let name = storage.chunkURL(chunk).lastPathComponent
        while true {
          guard let input = try readFile(name, in: cache) else { throw ImageStoreError.storage }
          defer { try? input.close() }
          do {
            var written = offset
            try XZ.decode(input, size: chunk.size) { bytes in
              try output.write(contentsOf: bytes)
              written += bytes.count
              progress(written)
            }
            break
          } catch ImageStoreError.invalidXZ {
            try replacements.discard(chunk, in: self, after: .invalidXZ)
            try output.seek(toOffset: UInt64(offset))
            try await download(chunk, using: downloader, replacements: &replacements) { _ in }
          }
        }
        offset += chunk.size
      }
      progress(offset)
    }
    try output.truncate(atOffset: UInt64(image.size))
    try output.synchronize()
  }

  func verify(_ image: Manifest.Image, progress: (Int) -> Void) throws {
    guard let file = try readFile(image.name, in: stage) else { throw ImageStoreError.storage }
    guard try matches(file, size: image.size, digest: image.digest, progress: progress)
    else { throw ImageStoreError.imageMismatch(image.name) }
  }

  func save(_ record: Data) throws {
    let file = try openPartial(ImageFiles.record, in: stage.fileDescriptor)
    defer { try? file.close() }
    try file.write(contentsOf: record)
    try file.synchronize()
    try syncFolder(stage.fileDescriptor)
  }

  func publish(syncRoot: (Int32) throws -> Void = syncFolder) throws {
    let current = ImageFiles.Folder.current.rawValue
    let stage = ImageFiles.Folder.stage.rawValue
    try Task.checkCancellation()
    _ = try Self.entries(in: self.stage, for: .stage)
    if let previous {
      _ = try Self.entries(in: previous, for: .current)
      guard Self.stillAtPath(previous.fileDescriptor, storage.current)
      else { throw ImageStoreError.destinationChanged }
    }
    try check()
    // A swap can also move an invalid file or symlink out of the way. Never
    // unlink the current entry before installing its replacement.
    let flags = UInt32(previous == nil ? RENAME_EXCL : RENAME_SWAP)
    try Task.checkCancellation()
    guard renameatx_np(rootFD, stage, rootFD, current, flags) == 0 else {
      throw errno == EEXIST ? ImageStoreError.destinationChanged : writeFailure()
    }
    do { try syncRoot(rootFD) } catch { throw ImageStoreError.publicationUnconfirmed }
  }
}

/// A failing `F_FULLFSYNC` falls back to `fsync`, so this reports only a failure of both.
private func syncFolder(_ fd: Int32) throws {
  guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw writeFailure() }
}
