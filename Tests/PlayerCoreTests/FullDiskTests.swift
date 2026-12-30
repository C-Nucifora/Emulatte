import Foundation
import Testing

@testable import PlayerCore

struct FullDiskTests {
  @Test func findsTheCauseInsideFoundationErrors() {
    let full = POSIXError(.ENOSPC)
    let quota = POSIXError(.EDQUOT)
    let wrapped = NSError(
      domain: NSCocoaErrorDomain, code: 512,
      userInfo: [NSUnderlyingErrorKey: NSError(
        domain: "outer", code: 1, userInfo: [NSUnderlyingErrorKey: quota as NSError])])
    let write = CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: full])
    let download = URLError(.cannotWriteToFile, userInfo: [NSUnderlyingErrorKey: quota])
    for error in [full, quota, CocoaError(.fileWriteOutOfSpace), wrapped, write, download] as [any Error] {
      #expect(FullDisk.isCause(of: error), "\(error)")
    }
  }

  @Test func leavesOtherErrorsAlone() {
    let others: [any Error] = [
      POSIXError(.EIO), CocoaError(.fileWriteNoPermission), CancellationError(),
      URLError(.cannotWriteToFile, userInfo: [NSUnderlyingErrorKey: POSIXError(.EACCES)]),
      PlayerError("No"), NSError(domain: "elsewhere", code: Int(ENOSPC)),
    ]
    for error in others { #expect(!FullDisk.isCause(of: error), "\(error)") }
  }

  @Test func impossibleStatfsFiguresAreUnknown() {
    #expect(VolumeSpace.bytes(available: 10, total: 100, block: 4096) == 40_960)
    #expect(VolumeSpace.bytes(available: 0, total: 100, block: 4096) == 0)
    #expect(VolumeSpace.bytes(available: 101, total: 100, block: 4096) == nil)
    #expect(VolumeSpace.bytes(available: 0, total: 0, block: 4096) == nil)
    #expect(VolumeSpace.bytes(available: 1, total: 100, block: 0) == nil)
    #expect(VolumeSpace.bytes(available: .max, total: .max, block: 4096) == nil)
    #expect(VolumeSpace.bytes(available: 1, total: .max, block: 4096) == nil)
  }

  @Test func theFallbackAnswersOnlyWithoutAReading() {
    let folder = FileManager.default.temporaryDirectory
    #expect(VolumeSpace.bytes([5, nil, 0], at: folder) { _ in 9 } == 5)
    #expect(VolumeSpace.bytes([0], at: folder) { _ in 9 } == 0)
    #expect(VolumeSpace.bytes([nil, -1], at: folder) { _ in 9 } == 9)
    #expect(VolumeSpace.bytes([nil], at: folder) { _ in nil } == nil)
    #expect(VolumeSpace.statfsBytes(at: folder) != nil)
    #expect(VolumeSpace.statfsBytes(at: folder.appending(path: "missing-\(UUID())")) == nil)
  }
}
