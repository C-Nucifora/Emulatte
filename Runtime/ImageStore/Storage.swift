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
func openPartial(_ url: URL) throws -> FileHandle {
  let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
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
    _ chunk: Manifest.Chunk, in storage: Storage, after failure: ImageStoreError
  ) throws {
    let url = storage.chunkURL(chunk)
    try storage.remove(url)
    try storage.remove(url.appendingPathExtension("part"))
    guard requested.insert(chunk.digest).inserted else { throw failure }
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

  func remove(_ url: URL) throws {
    do {
      try FileManager.default.removeItem(at: url)
    } catch CocoaError.fileNoSuchFile {}
  }

  func prepare() throws {
    try remove(stage)
    guard mkdir(stage.path, 0o700) == 0 else { throw writeFailure() }
    try removePlanted(cache, unless: S_IFDIR)
    guard mkdir(cache.path, 0o700) == 0 || errno == EEXIST else { throw writeFailure() }
  }

  /// Something else at a path the store owns would fail every later install.
  /// Opening a named pipe there would also wait forever. Links are not followed.
  private func removePlanted(_ url: URL, unless type: mode_t) throws {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return }
      throw ImageStoreError.storage
    }
    if info.st_mode & S_IFMT != type || (type == S_IFREG && info.st_nlink != 1) {
      try remove(url)
    }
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
    let folder = open(current.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard folder >= 0 else { return image }
    defer { close(folder) }
    let source = openat(folder, image.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard source >= 0 else { return image }
    defer { close(source) }
    var info = stat()
    let target = stage.appending(path: image.name)
    guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_size == expected.size, info.st_mode & S_IWUSR != 0,
      fclonefileat(source, AT_FDCWD, target.path, 0) == 0
    else { return image }
    do {
      try verify(expected, progress: progress)
      return writes
    } catch {
      // An unreadable clone is no more useful than a damaged one.
      try Task.checkCancellation()
      try remove(target)
      return image
    }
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

  private func chunks(for images: [Manifest.Image]) throws -> [Manifest.Chunk] {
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

  func missing(for images: [Manifest.Image], replacements: inout ChunkReplacements) throws
    -> [Manifest.Chunk]
  {
    try chunks(for: images).filter { chunk in
      try Task.checkCancellation()
      let url = chunkURL(chunk)
      try removePlanted(url, unless: S_IFREG)
      try removePlanted(url.appendingPathExtension("part"), unless: S_IFREG)
      if FileManager.default.fileExists(atPath: url.path) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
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
        try await downloader.download(chunk, to: chunkURL(chunk), progress: progress)
        return
      } catch ImageStoreError.damagedChunk {
        try replacements.discard(chunk, in: self, after: .damagedChunk)
      }
    }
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

  func assemble(
    _ image: Manifest.Image, downloader: Downloader, replacements: inout ChunkReplacements,
    progress: (Int) -> Void
  ) async throws {
    let output = try openPartial(stage.appending(path: image.name))
    defer { try? output.close() }
    var offset = 0
    for extent in image.extents {
      try Task.checkCancellation()
      switch extent {
      case .hole(let size), .retained(let size):
        offset += size
        try output.seek(toOffset: UInt64(offset))
      case .data(let chunk):
        let url = chunkURL(chunk)
        while true {
          let input = try FileHandle(forReadingFrom: url)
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
    try verify(image, at: stage.appending(path: image.name), progress: progress)
  }

  private func verify(_ image: Manifest.Image, at url: URL, progress: (Int) -> Void = { _ in }) throws {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    guard try matches(file, size: image.size, digest: image.digest, progress: progress)
    else { throw ImageStoreError.imageMismatch(image.name) }
  }

  func save(_ record: Data) throws {
    let file = try openPartial(stage.appending(path: ImageFiles.record))
    defer { try? file.close() }
    try file.write(contentsOf: record)
    try file.synchronize()
    let fd = open(stage.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { throw ImageStoreError.storage }
    defer { close(fd) }
    try sync(fd)
  }

  func publish(rootFD: Int32) throws {
    var info = stat()
    var flags = RENAME_EXCL
    if lstat(current.path, &info) == 0 {
      if info.st_mode & S_IFMT == S_IFDIR {
        flags = RENAME_SWAP
      } else {
        try Task.checkCancellation()
        // A directory that appeared since lstat must never be removed recursively.
        guard unlink(current.path) == 0 || errno == ENOENT else { throw writeFailure() }
      }
    }
    try Task.checkCancellation()
    guard renamex_np(stage.path, current.path, UInt32(flags)) == 0 else {
      throw writeFailure()
    }
    do { try sync(rootFD) } catch { throw ImageStoreError.publicationUnconfirmed }
  }

  /// A failing `F_FULLFSYNC` falls back to `fsync`, so this reports only a failure of both.
  private func sync(_ fd: Int32) throws {
    guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw writeFailure() }
  }
}
