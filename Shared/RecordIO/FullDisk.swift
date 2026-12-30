import Foundation

/// Recognises a write that failed because there was no room for it. Free space read beforehand
/// can't replace this. A full APFS volume still reports some.
package enum FullDisk {
  /// `code` is an `errno`. A used up quota counts too.
  package static func isCause(_ code: Int32) -> Bool { code == ENOSPC || code == EDQUOT }

  /// Foundation wraps the system's error, sometimes more than once.
  package static func isCause(of error: any Error) -> Bool {
    var next: NSError? = error as NSError
    while let current = next {
      switch current.domain {
      case NSPOSIXErrorDomain where isCause(Int32(truncatingIfNeeded: current.code)): return true
      case NSCocoaErrorDomain where current.code == CocoaError.fileWriteOutOfSpace.rawValue:
        return true
      default:
        // A Swift error can be stored in userInfo without an NSError bridge.
        guard let cause = current.userInfo[NSUnderlyingErrorKey] as? any Error else { return false }
        next = cause as NSError
      }
    }
    return false
  }
}
