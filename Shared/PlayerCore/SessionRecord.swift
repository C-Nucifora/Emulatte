import Darwin
import Foundation

/// Lock before creating a disk or starting the VM, even when two copies of
/// the application launch at the same time.
public final class SessionLock: Sendable {
  private let descriptor: Int32

  public init() throws {
    try PlayerPaths.privateDirectory(PlayerPaths.support)
    let path = PlayerPaths.support.appending(path: "Manager.lock").path
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw PlayerError("Could not open the session lock.") }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close(fd)
      throw PlayerError("Another copy of Emulatte is managing this session.")
    }
    descriptor = fd
  }

  deinit { close(descriptor) }
}

/// The manager advertises a session only after Android answers its first request.
/// The record contains no executable paths, APKs or credentials.
public struct SessionRecord: Codable, Sendable {
  public let id: UUID
  public let manager: pid_t
  public let runtime: URL
  /// Local engines use one rate for all displays. External engines do not
  /// report their primary refresh rate in the control protocol.
  public let refreshRate: Int?
  public var controlPath: String { runtime.appending(path: "control.sock").path }
  public var guest: GuestClient { GuestClient(runtime: runtime) }

  public init(runtime: URL, refreshRate: Int? = nil) {
    id = UUID()
    manager = getpid()
    self.runtime = runtime
    self.refreshRate = refreshRate
  }

  public func publish() throws {
    try JSONEncoder().encode(self).write(to: PlayerPaths.session, options: .atomic)
  }

  public static func current() -> SessionRecord? { current(at: PlayerPaths.session) }

  static func current(at url: URL) -> SessionRecord? {
    guard let data = try? Data(contentsOf: url),
      let record = try? JSONDecoder().decode(Self.self, from: data),
      record.manager > 1, kill(record.manager, 0) == 0, record.runtime.isFileURL
    else { return nil }
    return record
  }

  public func withdraw() { withdraw(at: PlayerPaths.session) }

  func withdraw(at url: URL) {
    guard manager == getpid(), Self.current(at: url)?.id == id else { return }
    try? FileManager.default.removeItem(at: url)
  }
}

/// A file lock survives app switches but not process death. Separate windows
/// can race to launch without both claiming the same virtio-gpu scanout.
public final class DisplayLease: Sendable {
  public let index: Int
  private let descriptor: Int32

  public convenience init(session: UUID, occupiedPorts: Set<Int>) throws {
    try self.init(session: session, occupiedPorts: occupiedPorts, support: PlayerPaths.support)
  }

  init(session: UUID, occupiedPorts: Set<Int>, support: URL) throws {
    let locks = support.appending(path: "Displays", directoryHint: .isDirectory)
    try PlayerPaths.privateDirectory(locks)
    // Scanout 0 is the guest's system and permission display.
    for candidate in 1..<16 where !occupiedPorts.contains(candidate) {
      let path = locks.appending(path: "\(candidate).lock").path
      let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0 else {
        throw PlayerError("Could not open a display lock. \(String(cString: strerror(errno)))")
      }
      if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        let owner = Array(Self.owner(session, getpid()).utf8)
        guard ftruncate(fd, 0) == 0,
          owner.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == owner.count
        else {
          close(fd)
          throw PlayerError("Could not record the window's display.")
        }
        descriptor = fd
        index = candidate
        return
      }
      let code = errno
      close(fd)
      guard code == EWOULDBLOCK else {
        throw PlayerError("Could not reserve a display. \(String(cString: strerror(code)))")
      }
    }
    throw PlayerError(
      "All 15 secondary displays are in use. Close an Android window and try again.")
  }

  private init(index: Int, descriptor: Int32) {
    self.index = index
    self.descriptor = descriptor
  }

  private static func owner(_ session: UUID, _ pid: pid_t) -> String {
    "\(session.uuidString):\(pid)"
  }

  /// Reclaim only locks that belong to this exact session and the exited
  /// launcher. A new owner or an external engine's own display is left alone.
  public static func abandoned(session: UUID, pid: pid_t) -> [DisplayLease] {
    abandoned(session: session, pid: pid, support: PlayerPaths.support)
  }

  static func abandoned(session: UUID, pid: pid_t, support: URL) -> [DisplayLease] {
    let owner = Array(Self.owner(session, pid).utf8)
    return (1..<16).compactMap { index in
      let path = support.appending(path: "Displays/\(index).lock").path
      let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
      guard fd >= 0 else { return nil }
      var bytes = [UInt8](repeating: 0, count: owner.count + 1)
      guard flock(fd, LOCK_EX | LOCK_NB) == 0,
        bytes.withUnsafeMutableBytes({ read(fd, $0.baseAddress, $0.count) }) == owner.count,
        bytes.dropLast().elementsEqual(owner)
      else {
        close(fd)
        return nil
      }
      return DisplayLease(index: index, descriptor: fd)
    }
  }

  /// A failed or interrupted unplug must leave the owner visible so the
  /// manager can retry it after the launcher exits.
  public func markDisconnected() { ftruncate(descriptor, 0) }

  deinit { close(descriptor) }
}
