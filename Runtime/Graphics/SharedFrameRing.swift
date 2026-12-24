import Accelerate
import Darwin
import FrameMemory
import Synchronization

/// A read-only mapping of one layout's "AVOF" shared memory: a 16 KiB little
/// endian header and three frame buffers that the producer fills in turn.
///
/// Sizes are validated once and kept here. Only the frame counter is read from
/// the header afterwards, so later writes to it cannot move a read out of
/// bounds. The mapping stays valid after the producer unlinks the name.
final class SharedFrameRing: @unchecked Sendable {
  private static let headerLength = 16384
  private static let pageLength = 16384
  private static let bufferCount = 3
  /// Largest 2D texture edge on Apple silicon.
  private static let maximumDimension = 16384
  /// `PSHMNAMLEN`, the leading slash included.
  private static let maximumNameLength = 31

  let layout: FrameLayout
  private let base: UnsafeMutableRawPointer
  private let length: Int
  private let bufferLength: Int

  init(name: String, layout: FrameLayout) throws {
    guard name.hasPrefix("/"), name.utf8.count > 1, name.utf8.count <= Self.maximumNameLength,
      !name.utf8.contains(0)
    else { throw FrameDisplayError.invalidName }
    guard (1...Self.maximumDimension).contains(layout.width),
      (1...Self.maximumDimension).contains(layout.height),
      layout.bytesPerRow == layout.width * 4
    else { throw FrameDisplayError.invalidLayout }

    let frameLength = layout.bytesPerRow * layout.height
    let bufferLength = (frameLength + Self.pageLength - 1) / Self.pageLength * Self.pageLength
    let length = Self.headerLength + Self.bufferCount * bufferLength

    let descriptor = player_open_frames(name)
    guard descriptor >= 0 else { throw FrameDisplayError.openFailed(errno: errno) }
    defer { close(descriptor) }
    var status = stat()
    guard fstat(descriptor, &status) == 0 else { throw FrameDisplayError.openFailed(errno: errno) }
    // macOS lets a shared memory object be sized only once, so it cannot
    // shrink under the mapping after this check.
    guard status.st_size >= off_t(length) else { throw FrameDisplayError.objectTooSmall }
    guard let base = mmap(nil, length, PROT_READ, MAP_SHARED, descriptor, 0), base != MAP_FAILED
    else {
      throw FrameDisplayError.mapFailed(errno: errno)
    }

    let expected: [(field: String, offset: Int, value: Int)] = [
      ("magic", 0, 0x464F_5641),  // "AVOF"
      ("version", 4, 1),
      ("generation", 8, Int(layout.generation)),
      ("width", 12, layout.width),
      ("height", 16, layout.height),
      ("bytesPerRow", 20, layout.bytesPerRow),
      ("format", 24, Int(layout.pixelFormat.rawValue)),
      ("bufferCount", 28, Self.bufferCount),
      ("bufferOffset", 32, Self.headerLength),
      ("bufferLength", 36, bufferLength),
    ]
    for entry in expected {
      let actual = UInt32(littleEndian: base.load(fromByteOffset: entry.offset, as: UInt32.self))
      guard Int(actual) == entry.value else {
        munmap(base, length)
        throw FrameDisplayError.headerMismatch(field: entry.field)
      }
    }

    self.layout = layout
    self.base = base
    self.length = length
    self.bufferLength = bufferLength
  }

  deinit {
    munmap(base, length)
  }

  /// Frames published so far; zero means none.
  var publishedSequence: UInt64 {
    UInt64(littleEndian: player_frame_sequence(base + 48))
  }

  /// Copies frame `sequence` into `destination` as opaque BGRA with packed
  /// rows. False if the producer may have started refilling that buffer
  /// during the copy, in which case `destination` must not be shown.
  func copyFrame(_ sequence: UInt64, into destination: UnsafeMutableRawPointer) -> Bool {
    guard sequence != 0 else { return false }
    // The buffer follows from the counter. The header's newest index is
    // written before the counter, so it can be one frame ahead of it.
    let index = Int(sequence % UInt64(Self.bufferCount))
    var source = vImage_Buffer(
      data: base + Self.headerLength + index * bufferLength,
      height: vImagePixelCount(layout.height),
      width: vImagePixelCount(layout.width),
      rowBytes: layout.bytesPerRow)
    var target = source
    target.data = destination

    let order: [UInt8] = layout.pixelFormat == .bgra ? [0, 1, 2, 3] : [2, 1, 0, 3]
    let opaque: [UInt8] = [0, 0, 0, 255]
    // Mask 1 takes the fourth channel from `opaque` instead of the source.
    let result = vImagePermuteChannelsWithMaskedInsert_ARGB8888(
      &source, &target, order, 1, opaque, vImage_Flags(kvImageNoFlags))
    guard result == kvImageNoError else { return false }

    // This buffer is next refilled for frame `sequence + 3`, which the
    // producer starts only after publishing `sequence + 2`.
    atomicMemoryFence(ordering: .acquiring)
    return publishedSequence &- sequence <= 1
  }

}
