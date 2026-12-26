import Foundation
import Testing

@testable import PlayerCore

struct SystemImageSizeTests {
  private func write<T: FixedWidthInteger>(_ value: T, at offset: Int, in data: inout Data) {
    withUnsafeBytes(of: value.bigEndian) {
      data.replaceSubrange(offset..<(offset + $0.count), with: $0)
    }
  }

  private func tree(_ name: String, size: UInt64) -> Data {
    var data = Data(count: 192)
    write(UInt64(1), at: 0, in: &data)
    write(UInt64(176), at: 8, in: &data)
    write(size, at: 20, in: &data)
    write(UInt32(name.utf8.count), at: 104, in: &data)
    data.replaceSubrange(180..<(180 + name.utf8.count), with: name.utf8)
    return data
  }

  private func image(_ descriptors: Data) -> Data {
    var header = Data(count: 256)
    header.replaceSubrange(0..<4, with: "AVB0".utf8)
    write(UInt64(64), at: 12, in: &header)
    write(UInt64(64 + descriptors.count), at: 20, in: &header)
    write(UInt64(64), at: 96, in: &header)
    write(UInt64(descriptors.count), at: 104, in: &header)
    return header + Data(count: 128) + descriptors
  }

  @Test func onlyTheSystemFilesystemContributesToAndroidStorage() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try PlayerPaths.privateDirectory(folder)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(SystemImageSize.read(in: folder) == nil)
    let file = folder.appending(path: "vbmeta_system.img")
    let bytes = image(tree("system_ext", size: 228_003_840) + tree("system", size: 1_180_057_600))
    try bytes.write(to: file)
    let system = try #require(SystemImageSize.read(in: folder))
    #expect(system == 1_180_057_600)
    let plan = try AndroidStorage(totalGB: 64, systemBytes: system)
    #expect(plan.dataGiB << 30 == 61_203_283_968 && plan.diagnostic == nil)
    let other = folder.appending(path: "other")
    try FileManager.default.moveItem(at: file, to: other)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
    #expect(SystemImageSize.read(in: folder) == nil)
  }

  @Test func truncatedAmbiguousOrOversizedFieldsGiveNoEstimate() {
    let system = tree("system", size: 1 << 30)
    let bytes = image(system)
    #expect(SystemImageSize.systemBytes(in: image(system + system)) == nil)
    #expect(SystemImageSize.systemBytes(in: image(tree("system_ext", size: 123))) == nil)
    for length in 0..<bytes.count {
      #expect(SystemImageSize.systemBytes(in: bytes.prefix(length)) == nil)
    }
    for offset in [0, 12, 20, 96, 104, 384 + 8, 384 + 20, 384 + 104] {
      var damaged = bytes
      write(UInt64.max, at: offset, in: &damaged)
      #expect(SystemImageSize.systemBytes(in: damaged) == nil)
    }
  }
}
