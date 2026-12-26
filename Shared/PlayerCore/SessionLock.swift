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
  #if os(Linux)
    private let ownerPID: pid_t

    // Tests model a child's copy without forking the multithreaded test runner.
    init?(inheriting lock: SessionLock, ownerPID: pid_t) {
      let copy = fcntl(lock.descriptor, F_DUPFD_CLOEXEC, 0)
      guard copy >= 0 else { return nil }
      descriptor = copy
      self.ownerPID = ownerPID
    }
  #endif

  public convenience init() throws {
    try self.init(support: PlayerPaths.support)
  }

  /// Older versions take only Manager.lock. A shared hold during a move
  /// keeps those versions out while other folders can still be moved.
  init(support: URL, shared: Bool = false) throws {
    try PlayerPaths.privateDirectory(support)
    let path = PlayerData.Support.manager.inFolder(support).path
    #if canImport(Darwin)
      let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    #else
      let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    #endif
    guard fd >= 0 else {
      SetupDiagnostics.record(.sessionLock(errno))
      throw PlayerError("Emulatte couldn’t check whether another copy is running. Quit Emulatte and try again. \(RuntimeLabels.report)")
    }
    guard flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
      close(fd)
      throw PlayerError("Another copy of Emulatte is managing this session.")
    }
    descriptor = fd
    #if os(Linux)
      ownerPID = getpid()
    #endif
  }

  deinit {
    #if os(Linux)
      // A child shares the lock until exec. Only the owner may unlock it,
      // and it must do so even if the child still has its descriptor.
      if getpid() == ownerPID {
        while flock(descriptor, LOCK_UN) != 0 && errno == EINTR {}
      }
    #endif
    close(descriptor)
  }
}

extension SessionLock {
  /// Whole-library removal already owns the exclusive lock. Opening it a
  /// second time for a dated folder would conflict with our own descriptor.
  func requireExclusive(in support: URL) throws {
    var held = stat(), current = stat()
    let url = PlayerData.Support.manager.inFolder(support)
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0, fstat(descriptor, &held) == 0,
      lstat(url.path, &current) == 0, held.st_ino == current.st_ino, held.st_dev == current.st_dev
    else { throw PlayerError("Emulatte no longer holds this library’s lock.") }
  }

  func removeFile(in support: URL) throws {
    try removeLockedFile(PlayerData.Support.manager.inFolder(support), descriptor: descriptor)
  }
}

/// Never unlink a replacement lock or a lock another copy still shares.
func removeLockedFile(_ file: URL, descriptor: Int32) throws {
  var held = stat(), current = stat()
  guard flock(descriptor, LOCK_EX | LOCK_NB) == 0,
    fstat(descriptor, &held) == 0, held.st_mode & S_IFMT == S_IFREG,
    lstat(file.path, &current) == 0,
    held.st_dev == current.st_dev, held.st_ino == current.st_ino,
    unlink(file.path) == 0
  else { throw PlayerError("Emulatte couldn’t remove the lock at this path.\n\n\(file.path)") }
}
