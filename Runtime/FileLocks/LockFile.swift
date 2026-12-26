import Darwin

/// Opens and tests files whose `flock` marks something as in use.
///
/// Such a lock lasts until every copy of its descriptor is closed. A process
/// that is starting another gives it copies of all its files. `O_CLOEXEC` closes
/// them once the new program runs, and until then they keep the lock. Whoever
/// asks in that moment hears that something is in use when nobody uses it.
public enum LockFile {
  /// `O_CLOFORK`, which never gives a new process the copy. Apple's SDK declares
  /// it only for the kernel. macOS 15 takes it from `open` and ignores it in
  /// `fcntl`. It belongs to the process and not the file, so it works on every
  /// file system.
  public static let closeOnFork: Int32 = 0x0800_0000

  /// Like `open(2)`. Use it for every file or folder that is going to be locked.
  public static func open(_ path: String, _ flags: Int32, _ mode: mode_t = 0) -> Int32 {
    Darwin.open(path, flags | O_CLOEXEC | closeOnFork, mode)
  }

  /// Whether someone holds an exclusive lock, through another descriptor. This
  /// takes no lock, so asking can't turn away a process that wants one.
  public static func isLocked(_ descriptor: Int32) -> Bool {
    exclusiveLockStatus(descriptor) == true
  }

  /// A folder move must distinguish a failed query from a free lock.
  public static func exclusiveLockStatus(_ descriptor: Int32) -> Bool? {
    // Only an exclusive lock stands in the way of a shared one.
    var lock = flock(
      l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_RDLCK), l_whence: Int16(SEEK_SET))
    guard fcntl(descriptor, F_GETLK, &lock) == 0 else { return nil }
    return lock.l_type != Int16(F_UNLCK)
  }
}
