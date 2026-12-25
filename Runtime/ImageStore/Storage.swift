import CryptoKit
import Darwin
import FileLocks
import Foundation

func openPartial(_ url: URL) throws -> FileHandle {
  let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw ImageStoreError.storage }
  let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
  else { throw ImageStoreError.storage }
  return handle
}

func matches(
  _ input: FileHandle, size: Int, digest: String, progress: (Int) -> Void = { _ in }
) throws -> Bool {
  guard try input.seekToEnd() == size else { return false }
  try input.seek(toOffset: 0)
  var hash = SHA256()
  var count = 0
  while let bytes = try input.read(upToCount: bufferSize) {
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
  var stage: URL { root.appending(path: "Staging") }
  var current: URL { root.appending(path: "Images") }
  var cache: URL { root.appending(path: "Chunks") }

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
    guard mkdir(stage.path, 0o700) == 0 else { throw ImageStoreError.storage }
    try removePlanted(cache, unless: S_IFDIR)
    guard mkdir(cache.path, 0o700) == 0 || errno == EEXIST else { throw ImageStoreError.storage }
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

  func installed(keys: [P256.Signing.PublicKey], verifyingSystemImages: Bool = false) throws
    -> Manifest?
  {
    var info = stat()
    if lstat(current.path, &info) != 0 {
      if errno == ENOENT { return nil }
      throw ImageStoreError.storage
    }
    guard info.st_mode & S_IFMT == S_IFDIR else { throw ImageStoreError.untrustedRecord }
    let url = current.appending(path: "installed.json")
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size <= Self.maxRecord
    else { throw ImageStoreError.untrustedRecord }
    let bytes = try Data(contentsOf: url)
    guard let record = try? JSONDecoder().decode(InstalledRecord.self, from: bytes)
    else { throw ImageStoreError.untrustedRecord }
    let manifest: Manifest
    do {
      manifest = try Manifest(
        bytes: record.manifest, signature: record.signature, keys: keys, appVersion: nil
      )
    } catch is ImageStoreError {
      throw ImageStoreError.untrustedRecord
    }
    if verifyingSystemImages {
      // The engine creates the data disks. Only the eight system images
      // in this package will be copied into the instance.
      for image in manifest.images where image.name != "userdata.img" {
        let url = current.appending(path: image.name)
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_size == image.size
        else { throw ImageStoreError.imageMismatch(image.name) }
        try verify(image, at: url)
      }
    }
    return manifest
  }

  func reuse(_ image: Manifest.Image, progress: (Int) -> Void) throws -> Bool {
    let source = current.appending(path: image.name)
    let target = stage.appending(path: image.name)
    var info = stat()
    // Without a trusted record, Images itself can be a link to another folder.
    guard lstat(current.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      // A second name elsewhere could still change the file after this check.
      info.st_nlink == 1, info.st_size == image.size
    else { return false }
    try FileManager.default.linkItem(at: source, to: target)
    do {
      try verify(image, progress: progress)
      return true
    } catch ImageStoreError.imageMismatch {
      // Never assemble into a hard link to the current installation.
      try remove(target)
      return false
    }
  }

  /// Return only the writes needed in Staging, or nil if the file is complete.
  func plan(
    _ image: Manifest.Image, replacing previous: Manifest.Image?, progress: (Int) -> Void
  ) throws -> Manifest.Image? {
    guard let previous, previous.digest != image.digest else {
      return try reuse(image, progress: progress) ? nil : image
    }
    guard let changes = image.changes(from: previous) else { return image }

    // Never patch a hard link to Images. Open the exact regular file we checked
    // and clone it before hashing, so the verified bytes belong to Staging.
    let folder = open(current.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard folder >= 0 else { return image }
    defer { close(folder) }
    let source = openat(folder, image.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard source >= 0 else { return image }
    defer { close(source) }
    var info = stat()
    let target = stage.appending(path: image.name)
    guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_size == previous.size, info.st_mode & S_IWUSR != 0,
      fclonefileat(source, AT_FDCWD, target.path, 0) == 0
    else { return image }
    do {
      try verify(previous, progress: progress)
      return changes
    } catch ImageStoreError.imageMismatch {
      try remove(target)
      return image
    }
  }

  func missing(for images: [Manifest.Image], replacements: inout ChunkReplacements) throws
    -> [Manifest.Chunk]
  {
    var seen = Set<String>()
    var missing = [Manifest.Chunk]()
    for image in images {
      for case .data(let chunk) in image.extents where seen.insert(chunk.digest).inserted {
        try Task.checkCancellation()
        let url = chunkURL(chunk)
        try removePlanted(url, unless: S_IFREG)
        try removePlanted(url.appendingPathExtension("part"), unless: S_IFREG)
        if FileManager.default.fileExists(atPath: url.path) {
          let file = try FileHandle(forReadingFrom: url)
          defer { try? file.close() }
          if try matches(file, size: chunk.compressedSize, digest: chunk.digest) { continue }
          try replacements.discard(chunk, in: self, after: .damagedChunk)
        }
        missing.append(chunk)
      }
    }
    return missing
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
    guard statfs(root.path, &info) == 0 else { throw ImageStoreError.storage }
    let block = Int(info.f_bsize)
    func allocated(_ bytes: Int) -> Int { ((bytes + block - 1) / block) * block }
    var required = allocated(record.count)
    for chunk in missing {
      var part = stat()
      let path = chunkURL(chunk).appendingPathExtension("part").path
      let saved = lstat(path, &part) == 0 ? Int(part.st_blocks) * 512 : 0
      required += max(0, allocated(chunk.compressedSize) - saved)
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
    guard available >= required else {
      throw ImageStoreError.insufficientSpace(required: required, available: available)
    }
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
    let file = try openPartial(stage.appending(path: "installed.json"))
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
        try remove(current)
      }
    }
    guard renamex_np(stage.path, current.path, UInt32(flags)) == 0 else {
      throw ImageStoreError.storage
    }
    do { try sync(rootFD) } catch { throw ImageStoreError.publicationUnconfirmed }
  }

  private func sync(_ fd: Int32) throws {
    guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw ImageStoreError.storage }
  }
}
