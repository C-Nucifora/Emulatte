// Adapted from Avo by the Avo contributors, Apache-2.0.
// Modified for APKInspector. See ThirdParty/AvoPackages for source and changes.

#if canImport(Darwin)
  import Darwin
#else
  import Glibc

  private extension stat {
    var st_mtimespec: timespec { st_mtim }
  }
#endif
import Foundation
import zlib

/// Random-access byte source for ZIP parsing.
protocol ZipSource: Sendable {
  var size: UInt64 { get }
  func read(at offset: UInt64, count: Int) throws -> [UInt8]
}

/// A file read with pread(2), safe to share across threads.
final class FileSource: ZipSource {
  let size: UInt64
  private let descriptor: Int32
  private let modified: (Int, Int)

  convenience init(url: URL) throws {
    guard url.isFileURL, !url.path.utf8.contains(0) else { throw PackageError.unknownFormat }
    let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else {
      throw PackageError.io("\(url.lastPathComponent): \(String(cString: strerror(errno)))")
    }
    try self.init(descriptor: descriptor)
  }

  /// Takes ownership of `descriptor` (closed when the source is released).
  init(descriptor: Int32) throws {
    self.descriptor = descriptor
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      let error = PackageError.io(String(cString: strerror(errno)))
      close(descriptor)
      throw error
    }
    guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
      close(descriptor)
      throw PackageError.unknownFormat
    }
    size = UInt64(info.st_size)
    modified = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
  }

  deinit { close(descriptor) }

  func checkUnchanged() throws {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else {
      throw PackageError.io(String(cString: strerror(errno)))
    }
    guard info.st_size == size, (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec) == modified
    else { throw PackageError.io("The file changed after inspection. Open it again.") }
  }

  func read(at offset: UInt64, count: Int) throws -> [UInt8] {
    guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
      throw PackageError.malformed("Read past the end of the file.")
    }
    return try Self.read(descriptor, at: offset, count: count)
  }

  static func read(_ descriptor: Int32, at offset: UInt64, count: Int) throws -> [UInt8] {
    if count == 0 { return [] }
    var buffer = [UInt8](repeating: 0, count: count)
    var done = 0
    while done < count {
      let n = buffer.withUnsafeMutableBytes { raw in
        pread(
          descriptor, raw.baseAddress?.advanced(by: done), count - done, off_t(offset) + off_t(done)
        )
      }
      if n < 0 {
        if errno == EINTR { continue }
        throw PackageError.io(String(cString: strerror(errno)))
      }
      if n == 0 { throw PackageError.malformed("The file ended early.") }
      done += n
    }
    return buffer
  }
}

struct MemorySource: ZipSource {
  let bytes: [UInt8]
  var size: UInt64 { UInt64(bytes.count) }

  func read(at offset: UInt64, count: Int) throws -> [UInt8] {
    guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
      throw PackageError.malformed("Read past the end of the data.")
    }
    let start = Int(offset)
    return Array(bytes[start..<(start + count)])
  }
}

/// A stored (uncompressed) entry of another archive, read in place.
struct WindowSource: ZipSource {
  let base: any ZipSource
  let start: UInt64
  let size: UInt64

  func read(at offset: UInt64, count: Int) throws -> [UInt8] {
    guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
      throw PackageError.malformed("Read past the end of the ZIP entry.")
    }
    guard start <= base.size, offset <= base.size - start else {
      throw PackageError.malformed("Invalid ZIP window.")
    }
    return try base.read(at: start + offset, count: count)
  }
}

struct ZipEntry: Sendable {
  let path: String
  let method: UInt16
  let crc32: UInt32
  let compressedSize: UInt64
  let uncompressedSize: UInt64
  let flags: UInt16
  let localHeaderOffset: UInt64
  /// Where the next entry or the central directory starts.
  var limit: UInt64 = 0

  var isDirectory: Bool { path.hasSuffix("/") }

  /// Android takes any UTF-8 name without a NUL, and F-Droid's own APK has colons in
  /// two Kotlin module names, so a colon is fine. Control characters and backslashes
  /// stay refused here.
  /// https://android.googlesource.com/platform/system/libziparchive/+/refs/tags/android-17.0.0_r2/entry_name_utils-inl.h
  static func isSafePath(_ path: String) -> Bool {
    guard !path.isEmpty, !path.utf8.contains(where: { $0 < 32 || $0 == 127 || $0 == 92 })
    else {
      return false
    }
    // Split the bytes. A String joins a slash to a combining mark after it.
    let name = path.utf8.last == UInt8(ascii: "/") ? path.utf8.dropLast() : path.utf8[...]
    return !name.isEmpty
      && name.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy {
        !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
      }
  }
}

/// ZIP and ZIP64 reader. Stored nested APKs share the original descriptor.
final class ZipArchive: Sendable {
  static let chunkSize = 1 << 20
  let entries: [ZipEntry]
  private let byPath: [String: Int]
  let source: any ZipSource
  let budget: InspectionBudget

  convenience init(url: URL) throws {
    try self.init(source: FileSource(url: url))
  }

  convenience init(data: Data) throws {
    try self.init(source: MemorySource(bytes: [UInt8](data)))
  }

  init(source: any ZipSource, budget: InspectionBudget = InspectionBudget()) throws {
    self.source = source
    self.budget = budget
    let directory = try Self.directory(in: source)
    try budget.useDirectory(directory.size)
    var entries = try Self.readEntries(in: source, directory: directory)
    try Self.separate(&entries, end: directory.offset)
    self.entries = entries
    var index: [String: Int] = [:]
    for (i, entry) in entries.enumerated() {
      guard index.updateValue(i, forKey: entry.path) == nil else {
        throw PackageError.malformed("Duplicate ZIP path \(entry.path).")
      }
    }
    byPath = index
  }

  func entry(_ path: String) -> ZipEntry? { byPath[path].map { entries[$0] } }

  func data(at path: String, limit: UInt64) throws -> Data {
    guard let entry = entry(path) else { throw PackageError.missingEntry(path) }
    return try data(of: entry, limit: limit)
  }

  func data(of entry: ZipEntry, limit: UInt64) throws -> Data {
    guard entry.uncompressedSize <= limit else {
      throw PackageError.entryTooLarge(entry.path, entry.uncompressedSize)
    }
    try budget.useMemory(entry.uncompressedSize)
    // Grow the buffer as bytes arrive. ZIP64 lengths can be forged.
    var result = Data()
    let binaryResource = entry.path == "AndroidManifest.xml" || entry.path == "resources.arsc"
    var checkedSize = false
    try stream(entry) { chunk in
      result.append(chunk)
      if binaryResource && !checkedSize && result.count >= 8 {
        let header = ByteCursor(Array(result.prefix(8)))
        guard try header.u32(at: 4) == entry.uncompressedSize else {
          throw PackageError.malformed("The Android resource length disagrees with its ZIP entry.")
        }
        checkedSize = true
      }
    }
    return result
  }

  func stream(_ entry: ZipEntry, _ body: (Data) throws -> Void) throws {
    let start = try dataOffset(of: entry)
    var crc = CRC32()
    var remaining = entry.uncompressedSize
    func emit(_ chunk: Data) throws {
      guard UInt64(chunk.count) <= remaining else {
        throw PackageError.malformed("\(entry.path) exceeds its declared size.")
      }
      remaining -= UInt64(chunk.count)
      crc.update(chunk)
      try body(chunk)
    }
    if entry.method == 0 {
      try copy(from: start, count: entry.compressedSize, emit)
    } else {
      try inflateEntry(entry, at: start, emit)
    }
    guard remaining == 0 else { throw PackageError.malformed("\(entry.path) ended early.") }
    guard crc.checksum == entry.crc32 else { throw PackageError.checksumMismatch(entry.path) }
  }

  func copy(from start: UInt64, count: UInt64, _ body: (Data) throws -> Void) throws {
    guard start <= source.size, count <= source.size - start else {
      throw PackageError.malformed("Invalid ZIP range.")
    }
    var offset: UInt64 = 0
    while offset < count {
      let amount = min(UInt64(Self.chunkSize), count - offset)
      try body(Data(try source.read(at: start + offset, count: Int(amount))))
      offset += amount
    }
  }

  /// ZIP carries raw DEFLATE. Deliver each output buffer before asking zlib for more.
  private func inflateEntry(_ entry: ZipEntry, at start: UInt64, _ emit: (Data) throws -> Void)
    throws
  {
    var stream = z_stream()
    guard
      inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
    else {
      throw PackageError.io("Could not initialise the ZIP decompressor.")
    }
    defer { inflateEnd(&stream) }
    // Keep one byte of headroom to detect excess output even for empty entries.
    var output = [UInt8](
      repeating: 0, count: Int(min(UInt64(Self.chunkSize), entry.uncompressedSize + 1)))
    var offset: UInt64 = 0
    var ended = false
    while offset < entry.compressedSize {
      let count = Int(min(UInt64(Self.chunkSize), entry.compressedSize - offset))
      let input = try source.read(at: start + offset, count: count)
      offset += UInt64(count)
      try input.withUnsafeBufferPointer { buffer in
        stream.next_in = UnsafeMutablePointer(mutating: buffer.baseAddress)
        stream.avail_in = uInt(buffer.count)
        defer { stream.next_in = nil }
        repeat {
          let before = stream.avail_in
          let written = UInt64(stream.total_out)
          guard written <= entry.uncompressedSize else {
            throw PackageError.malformed("Excess ZIP output.")
          }
          let capacity = min(UInt64(output.count), entry.uncompressedSize - written + 1)
          let status = output.withUnsafeMutableBufferPointer { buffer in
            stream.next_out = buffer.baseAddress
            stream.avail_out = uInt(capacity)
            defer { stream.next_out = nil }
            return inflate(&stream, Z_NO_FLUSH)
          }
          let produced = Int(capacity) - Int(stream.avail_out)
          guard
            status == Z_STREAM_END || (status == Z_OK && (produced > 0 || stream.avail_in < before))
          else {
            throw PackageError.malformed("Invalid DEFLATE stream in \(entry.path).")
          }
          if produced > 0 { try emit(Data(output.prefix(produced))) }
          if status == Z_STREAM_END {
            guard stream.avail_in == 0, offset == entry.compressedSize else {
              throw PackageError.malformed("Trailing compressed data in \(entry.path).")
            }
            ended = true
            break
          }
        } while stream.avail_in > 0 || offset == entry.compressedSize
      }
    }
    guard ended else { throw PackageError.malformed("Truncated DEFLATE stream in \(entry.path).") }
  }

  func nestedArchive(_ entry: ZipEntry) throws -> ZipArchive {
    try budget.openNested()
    if entry.method == 0 {
      let start = try dataOffset(of: entry)
      return try ZipArchive(
        source: WindowSource(base: source, start: start, size: entry.uncompressedSize),
        budget: budget)
    }
    let spool = try budget.extract(entry.uncompressedSize)
    let start = spool.size
    try stream(entry) { try spool.append($0) }
    return try ZipArchive(
      source: WindowSource(base: spool, start: start, size: entry.uncompressedSize),
      budget: budget)
  }

  // MARK: ZIP records

  /// Check the local header and payload bounds without reading the payload.
  func checkLocalHeader(of entry: ZipEntry) throws {
    _ = try dataOffset(of: entry)
  }

  private func dataOffset(of entry: ZipEntry) throws -> UInt64 {
    let cursor = ByteCursor(try source.read(at: entry.localHeaderOffset, count: 30))
    guard try cursor.u32(at: 0) == 0x0403_4B50, try cursor.u16(at: 6) == entry.flags,
      try cursor.u16(at: 8) == entry.method
    else {
      throw PackageError.malformed("Invalid local header for \(entry.path).")
    }
    let nameLength = Int(try cursor.u16(at: 26))
    let extraLength = Int(try cursor.u16(at: 28))
    let nameOffset = entry.localHeaderOffset + 30
    let start = nameOffset + UInt64(nameLength + extraLength)
    guard start <= entry.limit, entry.compressedSize <= entry.limit - start,
      try source.read(at: nameOffset, count: nameLength).elementsEqual(entry.path.utf8)
    else {
      throw PackageError.malformed("Invalid ZIP entry \(entry.path).")
    }
    // When bit 3 is set the sizes and CRC are supplied after the compressed data.
    if entry.flags & 8 == 0 {
      var compressed = UInt64(try cursor.u32(at: 18))
      var uncompressed = UInt64(try cursor.u32(at: 22))
      if compressed == zip64Sentinel || uncompressed == zip64Sentinel {
        let extra = try source.read(at: nameOffset + UInt64(nameLength), count: extraLength)
        var extended = try Self.zip64Field(extra[...])
        if uncompressed == zip64Sentinel { uncompressed = try extended.u64() }
        if compressed == zip64Sentinel { compressed = try extended.u64() }
      }
      guard try cursor.u32(at: 14) == entry.crc32, compressed == entry.compressedSize,
        uncompressed == entry.uncompressedSize
      else {
        throw PackageError.malformed("Inconsistent local sizes or checksum for \(entry.path).")
      }
    }
    return start
  }

  private struct Directory {
    let offset: UInt64
    let size: UInt64
    let count: UInt64
  }

  private static func directory(in source: any ZipSource) throws -> Directory {
    guard source.size >= 22 else { throw PackageError.notAZipArchive }
    let tailLength = Int(min(source.size, 22 + UInt64(UInt16.max)))
    let tailStart = source.size - UInt64(tailLength)
    let tail = try source.read(at: tailStart, count: tailLength)
    let cursor = ByteCursor(tail)
    guard
      let eocd = stride(from: tail.count - 22, through: 0, by: -1).first(where: { i in
        tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06
          && Int(tail[i + 20]) + (Int(tail[i + 21]) << 8) == tail.count - i - 22
      })
    else { throw PackageError.notAZipArchive }
    let diskCount = try cursor.u16(at: eocd + 8)
    guard try cursor.u32(at: eocd + 4) == 0, try cursor.u16(at: eocd + 10) == diskCount else {
      throw PackageError.malformed("Multi-disk archives are unsupported.")
    }
    var count = UInt64(diskCount)
    var size = UInt64(try cursor.u32(at: eocd + 12))
    var offset = UInt64(try cursor.u32(at: eocd + 16))
    var end = tailStart + UInt64(eocd)
    // libziparchive reads the ZIP64 record when a field here is full, and only then. A record
    // that Android skips must therefore name the same directory as this one.
    let full =
      diskCount == .max || size == UInt32.max || offset == UInt32.max
      || tail.count - eocd - 22 == Int(UInt16.max)
    var located = false
    if full, end >= 20 {
      var signature = ByteCursor(try source.read(at: end - 20, count: 4))
      located = try signature.u32() == 0x0706_4B50
    }
    // A 65,535-entry ZIP may use the ordinary end record. ZIP64 writers
    // can also include the extended record when all values fit in 32 bits.
    if size + offset != end || located {
      let ordinary = (count, size, offset)
      guard end >= 20 else { throw PackageError.malformed("Missing ZIP64 locator.") }
      var locator = ByteCursor(try source.read(at: end - 20, count: 20))
      guard try locator.u32() == 0x0706_4B50, try locator.u32() == 0 else {
        throw PackageError.malformed("Invalid ZIP64 locator.")
      }
      let zip64Offset = try locator.u64()
      guard try locator.u32() == 1, zip64Offset <= end - 20, end - 20 - zip64Offset >= 56 else {
        throw PackageError.malformed("Invalid ZIP64 offset.")
      }
      var record = ByteCursor(try source.read(at: zip64Offset, count: 56))
      guard try record.u32() == 0x0606_4B50, try record.u64() == end - 20 - zip64Offset - 12 else {
        throw PackageError.malformed("Invalid ZIP64 end record.")
      }
      try record.skip(4)  // Versions
      guard try record.u64() == 0 else { throw PackageError.malformed("Multi-disk ZIP64 archive.") }
      count = try record.u64()
      guard try record.u64() == count else {
        throw PackageError.malformed("Inconsistent ZIP64 entry count.")
      }
      size = try record.u64()
      offset = try record.u64()
      end = zip64Offset
      guard full || (count, size, offset) == ordinary else {
        throw PackageError.malformed("The ZIP64 record names another central directory.")
      }
    }
    guard offset <= end, size == end - offset, count <= size / 46 else {
      throw PackageError.malformed("Invalid ZIP central directory.")
    }
    return Directory(offset: offset, size: size, count: count)
  }

  private static func readEntries(in source: any ZipSource, directory: Directory) throws
    -> [ZipEntry]
  {
    var entries: [ZipEntry] = []
    var cursor = ByteCursor([])
    var offset = directory.offset
    let end = offset + directory.size
    // Each record has a fixed header and three variable-length fields.
    let longestRecord = 46 + 3 * Int(UInt16.max)
    for _ in 0..<directory.count {
      if cursor.remaining < longestRecord, UInt64(cursor.remaining) < end - offset {
        let count = Int(min(UInt64(chunkSize), end - offset))
        cursor = ByteCursor(try source.read(at: offset, count: count))
      }
      let start = cursor.offset
      guard try cursor.u32() == 0x0201_4B50 else {
        throw PackageError.malformed("Invalid central directory entry.")
      }
      try cursor.skip(4)
      let flags = try cursor.u16()
      let method = try cursor.u16()
      guard flags & 0x2041 == 0 else { throw PackageError.encrypted }
      guard method == 0 || method == 8 else { throw PackageError.unsupportedCompression(method) }
      try cursor.skip(4)
      let crc = try cursor.u32()
      var compressed = UInt64(try cursor.u32())
      var uncompressed = UInt64(try cursor.u32())
      let nameLength = Int(try cursor.u16())
      let extraLength = Int(try cursor.u16())
      let commentLength = Int(try cursor.u16())
      guard try cursor.u16() == 0 else { throw PackageError.malformed("Multi-disk archive entry.") }
      try cursor.skip(6)
      var localOffset = UInt64(try cursor.u32())
      let name = try cursor.slice(nameLength)
      let extra = try cursor.slice(extraLength)
      try cursor.skip(commentLength)
      if compressed == zip64Sentinel || uncompressed == zip64Sentinel
        || localOffset == zip64Sentinel
      {
        var extended = try zip64Field(extra)
        // libziparchive takes all three values from a complete field, whether or not the ones
        // above are full. Some writers add a disk number to it.
        let complete = extended.remaining == 24 || extended.remaining == 28
        if complete || uncompressed == zip64Sentinel { uncompressed = try extended.u64() }
        if complete || compressed == zip64Sentinel { compressed = try extended.u64() }
        if complete || localOffset == zip64Sentinel { localOffset = try extended.u64() }
      }
      guard localOffset <= directory.offset, directory.offset - localOffset >= 30,
        compressed <= directory.offset - localOffset - 30,
        method != 0 || compressed == uncompressed, uncompressed <= UInt64(Int64.max)
      else {
        throw PackageError.malformed("Invalid ZIP entry size or offset.")
      }
      guard let path = String(validating: name, as: UTF8.self), ZipEntry.isSafePath(path) else {
        throw PackageError.malformed("Invalid ZIP path.")
      }
      entries.append(
        ZipEntry(
          path: path, method: method, crc32: crc, compressedSize: compressed,
          uncompressedSize: uncompressed, flags: flags, localHeaderOffset: localOffset))
      offset += UInt64(cursor.offset - start)
    }
    guard offset == end else { throw PackageError.malformed("Incorrect ZIP entry count.") }
    return entries
  }

  /// Two entries that share bytes would let a small file expand many times over. The local headers
  /// can still add a longer extra field, so `dataOffset` checks each entry again when it is read.
  private static func separate(_ entries: inout [ZipEntry], end: UInt64) throws {
    var limit = end
    let order = entries.indices.sorted {
      entries[$0].localHeaderOffset > entries[$1].localHeaderOffset
    }
    for index in order {
      let entry = entries[index]
      let header = 30 + UInt64(entry.path.utf8.count)
      guard entry.localHeaderOffset <= limit, header <= limit - entry.localHeaderOffset,
        entry.compressedSize <= limit - entry.localHeaderOffset - header
      else { throw PackageError.malformed("The ZIP entry \(entry.path) overlaps another one.") }
      entries[index].limit = limit
      limit = entry.localHeaderOffset
    }
  }

  private static func zip64Field(_ extra: ArraySlice<UInt8>) throws -> ByteCursor {
    var fields = ByteCursor(Array(extra))
    while fields.remaining >= 4 {
      let tag = try fields.u16()
      let size = Int(try fields.u16())
      if tag == 1 { return ByteCursor(Array(try fields.slice(size))) }
      try fields.skip(size)
    }
    throw PackageError.malformed("Missing ZIP64 entry data.")
  }
}

private let zip64Sentinel = UInt64(UInt32.max)
