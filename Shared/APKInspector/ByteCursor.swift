// Adapted from Avo by the Avo contributors, Apache-2.0.
// Modified for APKInspector. See ThirdParty/AvoPackages for source and changes.

import Foundation
import zlib

/// Bounds-checked little-endian reader over a byte buffer.
struct ByteCursor {
  let bytes: [UInt8]
  private(set) var offset: Int

  init(_ bytes: [UInt8], offset: Int = 0) {
    self.bytes = bytes
    self.offset = offset
  }

  var remaining: Int { bytes.count - offset }

  func require(_ count: Int, at position: Int? = nil) throws(PackageError) {
    let start = position ?? offset
    guard start >= 0, count >= 0, start <= bytes.count, count <= bytes.count - start else {
      throw .malformed("Unexpected end of data at byte \(start).")
    }
  }

  mutating func u8() throws(PackageError) -> UInt8 {
    try require(1)
    defer { offset += 1 }
    return bytes[offset]
  }

  mutating func u16() throws(PackageError) -> UInt16 {
    try require(2)
    defer { offset += 2 }
    return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
  }

  mutating func u32() throws(PackageError) -> UInt32 {
    try require(4)
    defer { offset += 4 }
    return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
      | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
  }

  mutating func u64() throws(PackageError) -> UInt64 {
    let low = UInt64(try u32())
    return low | UInt64(try u32()) << 32
  }

  mutating func skip(_ count: Int) throws(PackageError) {
    try require(count)
    offset += count
  }

  mutating func slice(_ count: Int) throws(PackageError) -> ArraySlice<UInt8> {
    try require(count)
    defer { offset += count }
    return bytes[offset..<(offset + count)]
  }

  func u16(at position: Int) throws(PackageError) -> UInt16 {
    try require(2, at: position)
    return UInt16(bytes[position]) | UInt16(bytes[position + 1]) << 8
  }

  func u32(at position: Int) throws(PackageError) -> UInt32 {
    try require(4, at: position)
    return UInt32(bytes[position]) | UInt32(bytes[position + 1]) << 8
      | UInt32(bytes[position + 2]) << 16 | UInt32(bytes[position + 3]) << 24
  }
}

/// ZIP uses the IEEE CRC-32 of the uncompressed bytes.
struct CRC32 {
  private(set) var checksum: UInt32 = 0

  mutating func update(_ data: Data) {
    guard !data.isEmpty else { return }
    checksum = data.withUnsafeBytes { buffer in
      UInt32(crc32_z(uLong(checksum), buffer.bindMemory(to: Bytef.self).baseAddress, buffer.count))
    }
  }

  static func checksum(_ data: Data) -> UInt32 {
    var crc = CRC32()
    crc.update(data)
    return crc.checksum
  }
}
