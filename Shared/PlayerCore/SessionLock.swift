#if canImport(Darwin)
  import Darwin
  import FileLocks
#else
  import Glibc
#endif
import Foundation

/// Lock before creating a disk or starting the VM, even when two copies of
/// the application launch at the same time.
public final class SessionLock: Sendable {
  private let descriptor: Int32

  public convenience init() throws {
    try self.init(support: PlayerPaths.support)
  }

  /// Older versions take only Manager.lock. A shared hold during a move
  /// keeps those versions out while other folders can still be moved.
  init(support: URL, shared: Bool = false) throws {
    try PlayerPaths.privateDirectory(support)
    let path = support.appending(path: "Manager.lock").path
    #if canImport(Darwin)
      let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    #else
      let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    #endif
    guard fd >= 0 else { throw PlayerError("Could not open the session lock.") }
    guard flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
      close(fd)
      throw PlayerError("Another copy of Emulatte is managing this session.")
    }
    descriptor = fd
  }

  deinit { close(descriptor) }
}
