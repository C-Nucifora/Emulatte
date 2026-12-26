#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization

/// Counts what one package has used against `PackageLimits`. The archives inside a bundle share
/// the budget of the file that holds them.
final class InspectionBudget: Sendable {
  private struct State {
    var memory: UInt64 = 0
    var directories: UInt64 = 0
    var extracted: UInt64 = 0
    var extractionLimit: UInt64?
    var nested = 0
    var strings = 0
    var nodes = 0
    var typeChunks = 0
    /// The nested archives own the file, so it goes away with the last of them.
    weak var spool: SpoolFile?
  }

  private let state = Mutex(State())
  private let freeSpace: @Sendable () -> UInt64?

  init(
    freeSpace: @escaping @Sendable () -> UInt64? = {
      FreeSpace.bytes(at: FileManager.default.temporaryDirectory)
    }
  ) {
    self.freeSpace = freeSpace
  }

  func useMemory(_ bytes: UInt64) throws(PackageError) {
    try add(bytes, to: \.memory, limit: PackageLimits.memoryBytes, "Its files need too much memory.")
  }

  func useDirectory(_ bytes: UInt64) throws(PackageError) {
    try add(
      bytes, to: \.directories, limit: PackageLimits.directoryBytes, "It lists too many files.")
  }

  func useString(_ bytes: Int) throws(PackageError) {
    try add(bytes, to: \.strings, limit: PackageLimits.stringBytes, "It contains too much text.")
  }

  func useNodes(_ count: Int) throws(PackageError) {
    try add(count, to: \.nodes, limit: PackageLimits.xmlNodes, "Its manifests are too complex.")
  }

  func useTypeChunk() throws(PackageError) {
    try add(
      1, to: \.typeChunks, limit: PackageLimits.typeChunks, "Its resources are too complex.")
  }

  func openNested() throws(PackageError) {
    try add(
      1, to: \.nested, limit: PackageLimits.nestedArchives,
      "It holds more than \(PackageLimits.nestedArchives) APKs.")
  }

  /// Checks the limit before anything is written. This reserves no space on the disk, so the
  /// writes can still find it full. All the compressed APKs in a bundle share
  /// one file, so their number does not affect how many descriptors the app has open.
  func extract(_ bytes: UInt64) throws -> SpoolFile {
    guard
      let limit = state.withLock({ $0.extractionLimit })
        ?? freeSpace().map(PackageLimits.extractionBytes)
    else { throw PackageError.freeSpaceUnknown }
    state.withLock { $0.extractionLimit = limit }
    try add(
      bytes, to: \.extracted, limit: limit,
      "Its compressed APKs need more than half of the free space on this Mac.")
    if let spool = state.withLock({ $0.spool }) { return spool }
    let spool = try SpoolFile()
    state.withLock { $0.spool = spool }
    return spool
  }

  private func add<T: FixedWidthInteger & Sendable>(
    _ amount: T, to used: WritableKeyPath<State, T> & Sendable, limit: T, _ message: String
  ) throws(PackageError) {
    let fits = state.withLock { state in
      guard amount >= 0, state[keyPath: used] <= limit, amount <= limit - state[keyPath: used]
      else { return false }
      state[keyPath: used] += amount
      return true
    }
    guard fits else { throw .tooLargeToInspect(message) }
  }
}

/// Holds the unpacked APKs of one bundle, one after another.
final class SpoolFile: ZipSource {
  private let descriptor: Int32
  private let end = Mutex<UInt64>(0)
  var size: UInt64 { end.withLock { $0 } }

  init() throws {
    // tmpfile unlinks the file before returning it. Archive paths never reach the filesystem.
    guard let file = tmpfile() else { throw PackageError.system(errno) }
    defer { fclose(file) }
    let descriptor = fcntl(fileno(file), F_DUPFD_CLOEXEC, 0)
    guard descriptor >= 0 else { throw PackageError.system(errno) }
    self.descriptor = descriptor
  }

  /// Takes ownership of `descriptor`.
  init(descriptor: Int32) { self.descriptor = descriptor }

  deinit { close(descriptor) }

  func append(_ data: Data) throws {
    try end.withLock { end in
      try data.withUnsafeBytes { bytes in
        var written = 0
        while written < bytes.count {
          let count = pwrite(
            descriptor, bytes.baseAddress! + written, bytes.count - written, off_t(end))
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { throw PackageError.system(count < 0 ? errno : EIO) }
          written += count
          end += UInt64(count)
        }
      }
    }
  }

  func read(at offset: UInt64, count: Int) throws -> [UInt8] {
    let size = size
    guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
      throw PackageError.malformed("Read past the end of the unpacked APK.")
    }
    return try FileSource.read(descriptor, at: offset, count: count)
  }
}

package enum FreeSpace {
  /// Space that macOS reports for a new file, including what it would clear to make room. Some
  /// volumes report zero for the second figure. Nil if the volume doesn't say. Use it for a limit
  /// or a warning only. A write within it can still fail because the disk is full.
  package static func bytes(at folder: URL) -> UInt64? {
    #if canImport(Darwin)
      var folder = folder
      folder.removeAllCachedResourceValues()
      let values = try? folder.resourceValues(forKeys: [
        .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
      ])
      let sizes = [
        values?.volumeAvailableCapacity.map(Int64.init),
        values?.volumeAvailableCapacityForImportantUsage,
      ]
      if let known = sizes.compactMap({ $0 }).max() { return UInt64(max(known, 0)) }
      var info = statfs()
      guard statfs(folder.path, &info) == 0, info.f_blocks > 0 else { return nil }
      let (free, overflow) = info.f_bavail.multipliedReportingOverflow(by: UInt64(info.f_bsize))
      return overflow ? .max : free
    #else
      var info = statvfs()
      guard statvfs(folder.path, &info) == 0 else { return nil }
      return UInt64(info.f_bavail) * UInt64(info.f_frsize)
    #endif
  }
}
