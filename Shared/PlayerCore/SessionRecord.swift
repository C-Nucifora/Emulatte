import Darwin
import EngineClient
import FileLocks
import Foundation
import OSLog
import Synchronization
import RecordIO

/// The manager advertises a session only after Android answers its first request.
/// The record contains no executable paths, APKs or credentials.
public struct SessionRecord: Codable, Sendable {
  public let id: UUID
  public let manager: pid_t
  public let runtime: URL
  /// The Android instance that runs. Nil for an engine that somebody else
  /// started. A launcher checks this, but any program of this Mac user can edit it.
  public let instance: UUID?
  /// Present only between the guest's ready reply and the end of that connection.
  package private(set) var accessibilityGrant: UUID?
  /// Local engines use one rate for all displays. External engines do not
  /// report their primary refresh rate in the control protocol.
  public let refreshRate: Int?
  /// Where launchers ask for a private link. Nil for an engine with named sockets.
  public let service: String?

  /// How this process reaches the engine of each session that it has a way to.
  /// Nothing in the record itself opens a connection that was passed.
  private static let routes = Mutex<[UUID: EngineRoute]>([:])

  public static func setRoute(_ route: EngineRoute?, for session: UUID) {
    routes.withLock { $0[session] = route }
  }

  public var route: EngineRoute {
    Self.routes.withLock { $0[id] } ?? .runtime(runtime.path)
  }
  public var guest: GuestClient { GuestClient(route: route) }

  public init(
    id: UUID = UUID(), runtime: URL, instance: UUID? = nil, refreshRate: Int? = nil,
    service: String? = nil
  ) {
    self.id = id
    self.service = service
    manager = getpid()
    self.runtime = runtime
    self.instance = instance
    self.refreshRate = refreshRate
  }

  /// The manager's own window shows display 0. Its lease lasts as long as the
  /// session, so closing and reopening that window never contends for it.
  private static let systemLease = Mutex<DisplayLease?>(nil)

  public func publish() throws {
    Self.systemLease.withLock { lease in
      lease = nil
      lease = DisplayLease.system(session: id)
    }
    try publish(at: PlayerPaths.session)
  }

  /// Data's atomic write would leave the file readable by other accounts.
  func publish(at url: URL) throws {
    let data = try JSONEncoder().encode(self)
    let folder = url.deletingLastPathComponent()
    try PlayerPaths.privateDirectory(folder)
    let partial = PlayerData.sessionPartial(url).path
    let fd = open(partial, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    let failure = PlayerError("Emulatte couldn’t save the Android session. Check the free space on your Mac and try again.")
    guard fd >= 0 else { throw failure }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      try file.write(contentsOf: data)
      try RecoveredSettings.moveLargeFile(url, record: "Session", support: folder)
      guard rename(partial, url.path) == 0 else {
        throw failure
      }
    } catch {
      unlink(partial)
      throw error
    }
  }

  /// Replace just the grant. Never renew the display lease or republish a withdrawn session.
  package func publishAccessibilityGrant(_ grant: UUID?, at url: URL = PlayerPaths.session) throws {
    guard manager == getpid(), Self.current(at: url)?.id == id else {
      throw PlayerError("The Android session has ended.")
    }
    var record = self
    record.accessibilityGrant = grant
    try record.publish(at: url)
  }

  public static func current() -> SessionRecord? { trusted(at: PlayerPaths.session) }

  /// Launchers send input and file requests to the sockets this record names, so nobody else may
  /// be able to write the record or put a socket in that folder. Every program of
  /// this Mac user still can, so `EnginePeer` checks who answers on each connection.
  static func trusted(at url: URL) -> SessionRecord? {
    guard isPrivate(url.deletingLastPathComponent(), type: S_IFDIR) else { return nil }
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, isPrivate(info, type: S_IFREG),
      let data = try? RecordFile.read(file, limit: RecordFile.small), let record = decode(data),
      isPrivate(record.runtime, type: S_IFDIR)
    else { return nil }
    // Same rule as RuntimeConfiguration.validate. The folder's mode protects the sockets.
    // With a service there are none, and the launcher checks who runs that.
    for name in record.service == nil ? ["control.sock", "vsock.sock"] : [] {
      guard lstat(record.runtime.appending(path: name).path, &info) == 0,
        info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid()
      else { return nil }
    }
    return record
  }

  private static func isPrivate(_ url: URL, type: mode_t) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && isPrivate(info, type: type)
  }

  private static func isPrivate(_ info: stat, type: mode_t) -> Bool {
    info.st_mode & S_IFMT == type && info.st_uid == getuid() && info.st_mode & 0o077 == 0
  }

  /// Enough for the manager to recognise its own record. Use `trusted` before connecting.
  static func current(at url: URL) -> SessionRecord? {
    (try? RecordFile.read(url, limit: RecordFile.small)).flatMap(decode)
  }

  private static func decode(_ data: Data) -> SessionRecord? {
    guard let record = try? RecordFile.smallValue(Self.self, data: data),
      record.manager > 1, kill(record.manager, 0) == 0, record.runtime.isFileURL
    else { return nil }
    return record
  }

  public func withdraw() {
    Self.systemLease.withLock { $0 = nil }
    withdraw(at: PlayerPaths.session)
  }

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

  /// The surface broker checks display 0 like any other window, by the owner
  /// record and lock in `Displays/0.lock`. Without this lease the Android
  /// System window stays on the shared memory ring, so failure is not an error.
  static func system(session: UUID, support: URL = PlayerPaths.support) -> DisplayLease? {
    try? DisplayLease(session: session, occupiedPorts: [], support: support, displays: 0..<1)
  }

  init(
    session: UUID, occupiedPorts: Set<Int>, support: URL, displays: Range<Int> = 1..<16
  ) throws {
    let locks = PlayerData.Support.displays.inFolder(support)
    try PlayerPaths.privateDirectory(locks)
    // Scanout 0 is the guest's system and permission display.
    for candidate in displays where !occupiedPorts.contains(candidate) {
      let path = PlayerData.displayLock(candidate, in: support).path
      let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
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
    throw Self.noneFree
  }

  static let noneFree = PlayerError(
    "All 15 secondary displays are in use. Close an Android window and try again.")

  /// Takes a free display. If all are taken but one of them has no window, that one
  /// is on its way out, so this asks for `ports` again.
  public static func take(
    session: UUID, support: URL = PlayerPaths.support, clock: PanelClock = .awake,
    isolation: isolated (any Actor)? = #isolation,
    ports: () async throws -> Set<Int>
  ) async throws -> DisplayLease {
    let lease = try await PanelTurnover.take(
      clock: clock, ports: ports,
      lease: { occupied -> DisplayLease? in
        do {
          return try DisplayLease(session: session, occupiedPorts: occupied, support: support)
        } catch let error as PlayerError where error.message == noneFree.message { return nil }
      }, hasWindow: { hasWindow($0, session: session, support: support) })
    guard let lease else { throw noneFree }
    return lease
  }

  /// Whether the lock is taken and names a launcher of this session that runs. The
  /// manager also takes it for a moment, but writes no name.
  static func hasWindow(_ index: Int, session: UUID, support: URL) -> Bool {
    let fd = LockFile.open(PlayerData.displayLock(index, in: support).path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return LockFile.isLocked(fd) && namesLauncher(fd, of: session)
  }

  private static func namesLauncher(_ descriptor: Int32, of session: UUID) -> Bool {
    var bytes = [UInt8](repeating: 0, count: 64)
    let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
    guard let owner = PanelOwner(String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self))
    else { return false }
    return owner.session == session.uuidString && kill(owner.process, 0) == 0
  }

  /// For the manager, to switch off a display that nobody has. Nil if somebody does,
  /// and also if the lock is free but still names a launcher that runs. That one had
  /// no answer to its last command, and the manager follows it up when it exits.
  /// Leaves the name alone, which `abandoned` may still need.
  public static func claim(
    _ index: Int, session: UUID, support: URL = PlayerPaths.support
  ) -> DisplayLease? {
    let path = PlayerData.displayLock(index, in: support).path
    let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return nil }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close(fd)
      return nil
    }
    let lease = DisplayLease(index: index, descriptor: fd)
    return namesLauncher(fd, of: session) ? nil : lease
  }

  /// The turn to change any display. It ends with the value, or with the process.
  /// Whoever gets it writes a new ID, so that those who wait see the queue move.
  static func turn(support: URL = PlayerPaths.support) -> PanelChanges.Entry {
    // Before the first window of a new Mac account there is no folder yet.
    try? PlayerPaths.privateDirectory(PlayerData.Support.displays.inFolder(support))
    let path = PlayerData.displayChanges(in: support).path
    let fd = LockFile.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else {
      turnFailed(1, errno)
      return .unavailable
    }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      defer { close(fd) }
      guard code == EWOULDBLOCK else {
        turnFailed(2, code)
        return .unavailable
      }
      var bytes = [UInt8](repeating: 0, count: 36)
      let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
      return .taken(holder: String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self))
    }
    // One write of a fixed length. On a full disk it can fail. The turn is good all the
    // same, but those who wait can't see the queue move, and give up on it sooner.
    let id = Array(UUID().uuidString.utf8)
    if id.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) != id.count {
      turnFailed(3, errno)
    }
    return .turn(DisplayLease(index: -1, descriptor: fd))
  }

  private static let hasLoggedTurn = Mutex(false)
  /// Once for each process. Every change would fail for the same reason. The steps are
  /// 1 to open the lock, 2 to take it and 3 to write who has it.
  private static func turnFailed(_ step: Int32, _ code: Int32) {
    let isFirst = hasLoggedTurn.withLock { hasLogged in
      defer { hasLogged = true }
      return !hasLogged
    }
    guard isFirst else { return }
    Logger(subsystem: PlayerPaths.identifier, category: "Displays").error(
      "The turn to change displays failed at step \(step) with error \(code)")
  }

  private init(index: Int, descriptor: Int32) {
    self.index = index
    self.descriptor = descriptor
  }

  private static func owner(_ session: UUID, _ pid: pid_t) -> String {
    PanelOwner(session: session.uuidString, process: pid).text
  }

  /// A launcher readiness message is only a hint. Check its lease before using its port.
  package static func owns(
    port: Int, session: UUID, pid: pid_t, support: URL = PlayerPaths.support
  ) -> Bool {
    let path = PlayerData.displayLock(port, in: support).path
    let fd = LockFile.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == getuid(), info.st_mode & 0o077 == 0,
      LockFile.isLocked(fd)
    else { return false }
    let expected = owner(session, pid)
    var bytes = [UInt8](repeating: 0, count: expected.utf8.count + 1)
    let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
    return count == expected.utf8.count && bytes.prefix(count).elementsEqual(expected.utf8)
  }

  /// How long to wait for a lock whose owner has exited. The engine takes a
  /// shared lock for a moment to see who has a window. This is only asked once,
  /// so giving up then would keep the display plugged in until Android stops.
  /// A busy Mac can hold the engine up in that moment, and waiting costs nothing.
  static let reclaimPatience = Duration.seconds(5)

  /// Reclaim only locks that belong to this exact session and the exited
  /// launcher. A new owner or an external engine's own display is left alone.
  public static func abandoned(session: UUID, pid: pid_t) async -> [DisplayLease] {
    await abandoned(session: session, pid: pid, support: PlayerPaths.support)
  }

  // Tests can release a shared lock in the clock's pause, once this has seen it busy.
  static func abandoned(
    session: UUID, pid: pid_t, support: URL, patience: Duration = reclaimPatience,
    clock: PanelClock = .awake
  ) async -> [DisplayLease] {
    let end = clock.now() + patience
    var leases: [DisplayLease] = []
    for index in 1..<16 {
      var attempt = reclaim(index, session: session, pid: pid, support: support)
      while case .busy = attempt, clock.now() < end, !Task.isCancelled {
        try? await clock.pause(.milliseconds(10))
        attempt = reclaim(index, session: session, pid: pid, support: support)
      }
      if case .reclaimed(let lease) = attempt { leases.append(lease) }
    }
    return leases
  }

  enum Reclaim {
    case reclaimed(DisplayLease)
    /// The record names the exited launcher, and someone has the lock.
    case busy
    case notAbandoned
  }

  static func reclaim(_ index: Int, session: UUID, pid: pid_t, support: URL) -> Reclaim {
    let owner = Array(Self.owner(session, pid).utf8)
    let path = PlayerData.displayLock(index, in: support).path
    let fd = LockFile.open(path, O_RDWR | O_NOFOLLOW)
    guard fd >= 0 else { return .notAbandoned }
    func isRecorded() -> Bool {
      var bytes = [UInt8](repeating: 0, count: owner.count + 1)
      return bytes.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, $0.count, 0) })
        == owner.count && bytes.dropLast().elementsEqual(owner)
    }
    // Look again under the lock, because a new owner can write its name until then.
    if isRecorded() {
      if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        if isRecorded() { return .reclaimed(DisplayLease(index: index, descriptor: fd)) }
      } else if errno == EWOULDBLOCK {
        close(fd)
        return .busy
      }
    }
    close(fd)
    return .notAbandoned
  }

  /// A failed or interrupted unplug must leave the owner visible so the
  /// manager can retry it after the launcher exits.
  public func markDisconnected() { ftruncate(descriptor, 0) }

  deinit { close(descriptor) }
}
