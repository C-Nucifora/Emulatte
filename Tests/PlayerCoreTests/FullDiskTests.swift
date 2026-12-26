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
    for error in [full, quota, CocoaError(.fileWriteOutOfSpace), wrapped] as [any Error] {
      #expect(FullDisk.isCause(of: error), "\(error)")
    }
  }

  @Test func leavesOtherErrorsAlone() {
    let others: [any Error] = [
      POSIXError(.EIO), CocoaError(.fileWriteNoPermission), CancellationError(),
      PlayerError("No"), NSError(domain: "elsewhere", code: Int(ENOSPC)),
    ]
    for error in others { #expect(!FullDisk.isCause(of: error), "\(error)") }
  }
}
