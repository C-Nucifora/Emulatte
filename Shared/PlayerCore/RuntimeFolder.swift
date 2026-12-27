#if os(macOS)
  import Darwin
  import EngineClient
  import FileLocks
  import Foundation

  /// Marks a runtime folder as Emulatte's own, and as in use for as long as this lives. The
  /// kernel lets go of the lock when the manager dies.
  final class RuntimeMark: Sendable {
    private let descriptor: Int32

    init(in runtime: URL) throws {
      // Locked from the first moment, so nobody can take the folder for a dead one.
      descriptor = LockFile.open(
        PlayerData.runtimeMarker(runtime).path,
        O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
      guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit { close(descriptor) }
  }

  extension PlayerData {
    /// Removes what a manager that was killed left in the temporary folder. A folder stays
    /// if its mark is missing or locked, or if an engine still answers in it.
    func removeDeadRuntimes() {
      let files = FileManager.default
      for name in (try? files.contentsOfDirectory(atPath: temporary.path)) ?? [] {
        let folder = temporary.appending(component: name)
        guard Self.isRuntimeName(name), Self.isDead(folder) else { continue }
        try? files.removeItem(at: folder)
      }
    }

    private static func isDead(_ runtime: URL) -> Bool {
      var info = stat()
      guard lstat(runtime.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == getuid()
      else { return false }
      let mark = LockFile.open(runtimeMarker(runtime).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
      guard mark >= 0 else { return false }
      defer { close(mark) }
      guard fstat(mark, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        LockFile.exclusiveLockStatus(mark) == false
      else { return false }
      // Older versions leave the mark unlocked, and their engine can outlive them.
      return ["control.sock", "vsock.sock"].allSatisfy {
        !answers(runtime.appending(component: $0).path)
      }
    }

    /// True as well if it can't be told.
    private static func answers(_ socket: String) -> Bool {
      do {
        close(try LineSocket.connect(to: socket))
        return true
      } catch EngineError.cannotConnect(_, let code) {
        return code != ENOENT && code != ECONNREFUSED
      } catch { return true }
    }
  }
#endif
