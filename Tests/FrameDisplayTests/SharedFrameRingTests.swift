import Darwin
import Foundation
import FrameMemoryTestSupport
import Testing

@testable import FrameDisplay

@Suite("Shared frame ring")
struct SharedFrameRingTests {
  @Test(arguments: ["", "/", "frames", "/a\0b", "/" + String(repeating: "é", count: 16)])
  func rejectsInvalidName(name: String) {
    #expect(throws: FrameDisplayError.invalidName) {
      try SharedFrameRing(name: name, layout: smallLayout())
    }
  }

  @Test(
    arguments: [
      (0, 2, 0), (2, 0, 8), (16_385, 1, 65_540), (1, 16_385, 4),
      (Int.max, 1, 4), (2, 2, 7), (2, 2, 12),
    ])
  func rejectsInvalidLayout(width: Int, height: Int, stride: Int) {
    let layout = FrameLayout(
      generation: 1, width: width, height: height, bytesPerRow: stride, pixelFormat: .bgra)
    #expect(throws: FrameDisplayError.invalidLayout) {
      try SharedFrameRing(name: "/frames", layout: layout)
    }
  }

  @Test func requiresSpaceForAllThreeSlots() throws {
    try withFrameMemory(slotCount: 2) { name, _ -> Void in
      #expect(throws: FrameDisplayError.objectTooSmall) {
        try SharedFrameRing(name: name, layout: smallLayout())
      }
    }
  }

  @Test(
    arguments: [
      ("magic", 0, 0), ("version", 4, 2), ("generation", 8, 7),
      ("width", 12, 3), ("height", 16, 3), ("bytesPerRow", 20, 12),
      ("format", 24, 1), ("bufferCount", 28, 2), ("bufferOffset", 32, 0),
      ("bufferLength", 36, 16),
    ] as [(String, Int, UInt32)])
  func reportsMismatchedHeaderField(field: String, offset: Int, value: UInt32) throws {
    try withFrameMemory { name, base in
      base.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self)
      #expect(throws: FrameDisplayError.headerMismatch(field: field)) {
        try SharedFrameRing(name: name, layout: smallLayout())
      }
    }
  }

  @Test(arguments: [FrameLayout.PixelFormat.bgra, .rgba])
  func copiesPackedRowsAsOpaqueBGRAAfterUnlink(format: FrameLayout.PixelFormat) throws {
    let layout = smallLayout(format)
    let (name, ring) = try withFrameMemory(layout) { name, base in
      let ring = try SharedFrameRing(name: name, layout: layout)
      let pixels: [UInt8] = [
        1, 2, 3, 0, 4, 5, 6, 32,
        7, 8, 9, 128, 10, 11, 12, 255,
      ]
      let slot = UnsafeMutableRawBufferPointer(start: base + 2 * framePage, count: pixels.count)
      slot.copyBytes(from: pixels)
      publish(1, at: base)
      return (name, ring)
    }

    #expect(throws: FrameDisplayError.openFailed(errno: ENOENT)) {
      try SharedFrameRing(name: name, layout: layout)
    }
    #expect(ring.layout == layout)
    let expected: [UInt8] =
      format == .bgra
      ? [1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255]
      : [3, 2, 1, 255, 6, 5, 4, 255, 9, 8, 7, 255, 12, 11, 10, 255]
    #expect(copiedFrame(1, from: ring) == expected)
  }

  @Test func rejectsFramesOnceTheirSlotCanBeReused() throws {
    try withFrameMemory { name, base in
      let ring = try SharedFrameRing(name: name, layout: smallLayout())
      #expect(ring.publishedSequence == 0)
      #expect(copiedFrame(0, from: ring) == nil)

      // The producer can advance the newest index before publishing the counter.
      base.storeBytes(of: UInt32(2).littleEndian, toByteOffset: 40, as: UInt32.self)
      base.storeBytes(of: UInt8(30), toByteOffset: framePage, as: UInt8.self)
      base.storeBytes(of: UInt8(10), toByteOffset: 2 * framePage, as: UInt8.self)
      base.storeBytes(of: UInt8(20), toByteOffset: 3 * framePage, as: UInt8.self)
      let first: UInt64 = 1 << 32  // Slot 1, with the high word set.
      publish(first, at: base)
      #expect(ring.publishedSequence == first)
      #expect(copiedFrame(first, from: ring)?.first == 10)
      #expect(copiedFrame(first + 1, from: ring) == nil)

      publish(first + 1, at: base)
      #expect(copiedFrame(first, from: ring)?.first == 10)
      #expect(copiedFrame(first + 1, from: ring)?.first == 20)

      publish(first + 2, at: base)
      #expect(copiedFrame(first, from: ring) == nil)
      #expect(copiedFrame(first + 2, from: ring)?.first == 30)
      base.storeBytes(of: UInt8(40), toByteOffset: 2 * framePage, as: UInt8.self)
      publish(first + 3, at: base)
      #expect(copiedFrame(first + 3, from: ring)?.first == 40)
    }
  }

  @Test(arguments: [(2048, 1), (2049, 2)])
  func roundsEachSlotUpToAFullPage(width: Int, pages: Int) throws {
    let layout = FrameLayout(
      generation: 0, width: width, height: 2, bytesPerRow: width * 4, pixelFormat: .bgra)
    let slotLength = pages * framePage
    try withFrameMemory(layout, slotLength: slotLength) { name, base in
      let ring = try SharedFrameRing(name: name, layout: layout)
      let lastPixel = framePage + 2 * slotLength + layout.bytesPerRow * layout.height - 4
      base.storeBytes(of: UInt8(42), toByteOffset: lastPixel, as: UInt8.self)
      publish(2, at: base)
      let bytes = try #require(copiedFrame(2, from: ring))
      #expect(Array(bytes.suffix(4)) == [42, 0, 0, 255])
    }
  }
}

private let framePage = 16_384

private func smallLayout(_ format: FrameLayout.PixelFormat = .bgra) -> FrameLayout {
  FrameLayout(generation: 0x8000_0007, width: 2, height: 2, bytesPerRow: 8, pixelFormat: format)
}

private func withFrameMemory<Result>(
  _ layout: FrameLayout = smallLayout(), slotLength: Int = framePage, slotCount: Int = 3,
  _ body: (String, UnsafeMutableRawPointer) throws -> Result
) throws -> Result {
  let name = "/\(UUID().uuidString.prefix(30))"
  let descriptor = player_create_test_frames(name)
  try #require(descriptor >= 0, "shm_open failed with errno \(errno)")
  defer {
    #expect(shm_unlink(name) == 0)
    #expect(close(descriptor) == 0)
  }

  let length = framePage + slotCount * slotLength
  try #require(ftruncate(descriptor, off_t(length)) == 0)
  let base = try #require(mmap(nil, length, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0))
  try #require(base != MAP_FAILED)
  defer { #expect(munmap(base, length) == 0) }

  let header: [UInt32] = [
    0x464F_5641, 1, layout.generation, UInt32(layout.width), UInt32(layout.height),
    UInt32(layout.bytesPerRow), layout.pixelFormat == .bgra ? 0 : 1,
    3, UInt32(framePage), UInt32(slotLength),
  ]
  for (index, word) in header.enumerated() {
    base.storeBytes(of: word.littleEndian, toByteOffset: 4 * index, as: UInt32.self)
  }
  return try body(name, base)
}

private func publish(_ sequence: UInt64, at base: UnsafeMutableRawPointer) {
  base.storeBytes(of: sequence.littleEndian, toByteOffset: 48, as: UInt64.self)
}

private func copiedFrame(_ sequence: UInt64, from ring: SharedFrameRing) -> [UInt8]? {
  var bytes = [UInt8](repeating: 0, count: ring.layout.bytesPerRow * ring.layout.height)
  let valid = bytes.withUnsafeMutableBytes { ring.copyFrame(sequence, into: $0.baseAddress!) }
  return valid ? bytes : nil
}
