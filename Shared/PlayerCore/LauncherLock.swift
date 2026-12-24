import Darwin
import Foundation

/// Belongs to the one copy of Emulatte that may rebuild every launcher.
///
/// Launchers hold a copy of the program that made them, and a manager refuses
/// any other. A second, different copy must therefore leave them alone while
/// the first is open. The lock ends with this object or with the process.
public final class LauncherLock: Sendable {
  private let descriptor: Int32

  /// Returns nil if another copy has the lock.
  public convenience init?() { self.init(support: PlayerPaths.support) }

  init?(support: URL) {
    guard (try? PlayerPaths.privateDirectory(support)) != nil else { return nil }
    let path = support.appending(path: "Launchers.lock").path
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return nil }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close(fd)
      return nil
    }
    descriptor = fd
  }

  deinit { close(descriptor) }
}

extension SessionLock {
  /// Whether a copy of Emulatte is managing Android. Only ask while this copy
  /// is not, because its own lock counts too.
  public static var isTaken: Bool { isTaken(support: PlayerPaths.support) }

  static func isTaken(support: URL) -> Bool {
    let fd = open(support.appending(path: "Manager.lock").path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
  }
}
