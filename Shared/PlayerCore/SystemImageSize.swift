#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation

/// The system filesystem fits inside the image described by Android's
/// AvbHashtreeDescriptor. Use its size only for planning a new data disk.
/// The engine still verifies the images before boot.
enum SystemImageSize {
  static func read(in images: URL) -> Int64? {
    let path = images.appending(path: "vbmeta_system.img").path
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    // Match the engine's VBMETA_MAX. Padding after the metadata isn't used.
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      let bytes = try? handle.read(upToCount: 64 << 10)
    else { return nil }
    return systemBytes(in: bytes)
  }

  static func systemBytes(in bytes: Data) -> Int64? {
    // AVB uses big-endian offsets. Check each range against its enclosing
    // block before adding offsets or advancing to the next descriptor.
    func number(_ block: Data, _ offset: Int, width: Int = 8) -> UInt64 {
      block.dropFirst(offset).prefix(width).reduce(0) { ($0 << 8) | UInt64($1) }
    }
    func slice(_ block: Data, offset: UInt64, count: UInt64) -> Data? {
      guard offset <= block.count, count <= block.count - Int(offset) else { return nil }
      return block.dropFirst(Int(offset)).prefix(Int(count))
    }

    // AvbVBMetaImageHeader, then authentication and auxiliary blocks.
    guard bytes.count >= 256, bytes.starts(with: "AVB0".utf8),
      let auxiliary = slice(bytes.dropFirst(256), offset: number(bytes, 12), count: number(bytes, 20)),
      var descriptors = slice(auxiliary, offset: number(bytes, 96), count: number(bytes, 104))
    else { return nil }
    var size: Int64?
    while !descriptors.isEmpty {
      guard descriptors.count >= 16 else { return nil }
      let length = number(descriptors, 8)
      guard length.isMultiple(of: 8), length <= descriptors.count - 16 else { return nil }
      let descriptor = descriptors.prefix(16 + Int(length))
      descriptors = descriptors.dropFirst(descriptor.count)
      guard number(descriptor, 0) == 1 else { continue } // AVB_DESCRIPTOR_TAG_HASHTREE
      guard descriptor.count >= 180,
        let name = slice(descriptor, offset: 180, count: number(descriptor, 104, width: 4))
      else { return nil }
      guard name.elementsEqual("system".utf8) else { continue }
      guard size == nil, let value = Int64(exactly: number(descriptor, 20)), value > 0 else { return nil }
      size = value
    }
    return size
  }
}
