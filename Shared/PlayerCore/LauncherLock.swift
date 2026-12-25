import Darwin
import FileLocks
import Foundation

/// Belongs to the one open copy of Emulatte.
///
/// Two copies would save old settings over each other and both answer a
/// launcher. Launchers also hold a copy of the program that made them, and a
/// manager refuses any other. The launchers themselves never take this lock.
/// It ends with this object or with the process.
public final class LauncherLock: Sendable {
  private let descriptor: Int32

  /// Returns nil if another copy has the lock.
  public convenience init?() { self.init(support: PlayerPaths.support) }

  init?(support: URL) {
    guard (try? PlayerPaths.privateDirectory(support)) != nil else { return nil }
    let path = support.appending(path: "Launchers.lock").path
    let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return nil }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close(fd)
      return nil
    }
    descriptor = fd
  }

  deinit { close(descriptor) }

  public enum Claim: Sendable {
    case mine(LauncherLock)
    case taken
    /// The folder can't be used. That is no other copy, so open and say what is wrong.
    case unavailable
  }

  public static func claim() -> Claim { claim(support: PlayerPaths.support) }

  static func claim(support: URL) -> Claim {
    if let lock = LauncherLock(support: support) { return .mine(lock) }
    if isLocked("Launchers.lock", in: support) { return .taken }
    // The other copy can have quit between the two.
    return LauncherLock(support: support).map(Claim.mine) ?? .unavailable
  }
}

/// Whether some process holds this lock, including the one that asks. Asking
/// takes no lock, or a copy starting at that moment would be refused.
private func isLocked(_ name: String, in support: URL) -> Bool {
  let fd = LockFile.open(support.appending(path: name).path, O_RDONLY | O_NOFOLLOW)
  guard fd >= 0 else { return false }
  defer { close(fd) }
  return LockFile.isLocked(fd)
}

extension SessionLock {
  /// Whether a copy of Emulatte is managing Android. Only ask while this copy
  /// is not, because its own lock counts too.
  public static var isTaken: Bool { isTaken(support: PlayerPaths.support) }

  static func isTaken(support: URL) -> Bool { isLocked("Manager.lock", in: support) }
}
