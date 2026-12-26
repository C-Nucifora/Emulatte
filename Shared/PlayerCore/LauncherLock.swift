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

  private init(descriptor: Int32) { self.descriptor = descriptor }

  deinit { close(descriptor) }

  public enum Claim: Sendable {
    case mine(LauncherLock)
    case taken
    /// The folder can't be used. That is no other copy, so open and say what is wrong.
    case unavailable
  }

  /// One attempt gives the whole answer. Looking again after a refusal could find
  /// that one copy had quit and another had taken its place.
  public static func claim(support: URL = PlayerPaths.support) -> Claim {
    guard (try? PlayerPaths.privateDirectory(support)) != nil else { return .unavailable }
    let path = PlayerData.Support.launchers.inFolder(support).path
    let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return .unavailable }
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      let code = errno
      if code == EINTR { continue }
      close(fd)
      return code == EWOULDBLOCK ? .taken : .unavailable
    }
    return .mine(LauncherLock(descriptor: fd))
  }
}

/// Whether some process holds this lock, including the one that asks. Asking
/// takes no lock, or a copy starting at that moment would be refused.
private func isLocked(_ name: PlayerData.Support, in support: URL) -> Bool {
  let fd = LockFile.open(name.inFolder(support).path, O_RDONLY | O_NOFOLLOW)
  guard fd >= 0 else { return false }
  defer { close(fd) }
  return LockFile.isLocked(fd)
}

extension SessionLock {
  /// Whether a copy of Emulatte is managing Android. Only ask while this copy
  /// is not, because its own lock counts too.
  public static var isTaken: Bool { isTaken(support: PlayerPaths.support) }

  static func isTaken(support: URL) -> Bool { isLocked(.manager, in: support) }
}

extension LauncherLock {
  package func removeFile() throws {
    try removeLockedFile(PlayerData.Support.launchers.inFolder(PlayerPaths.support), descriptor: descriptor)
  }
}
