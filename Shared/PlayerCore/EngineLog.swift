import Darwin
import EngineClient
import Foundation

/// The engine's standard error and output, in engine.log in the instance folder.
/// An app opened from Finder would otherwise lose the reason a start failed.
///
/// The engine writes to the file itself and not through a pipe to the app. It has
/// to go on writing while it shuts Android down after the app has gone, and a
/// write that fails ends it.
///
/// So nothing here can make the engine wait, and a line can arrive at any moment.
/// While it runs, a full log therefore only gives back the space of its oldest
/// lines, which are in engine.1.log by then. The file keeps its length and starts
/// with a hole. It becomes short again when the next run starts.
public final class EngineLog: @unchecked Sendable {  // Every property is immutable.
  static let name = "engine.log"
  static let oldName = "engine.1.log"
  /// The size that moves the log to engine.1.log, the same as the console logs.
  static let rotationBytes: off_t = 16 << 20
  /// Disk space set aside, so a full volume is less likely to fail the engine's
  /// next line while it waits for room.
  static let reserveBytes: off_t = 1 << 20
  /// How much of the end of the log is searched for the reason.
  static let searchBytes: off_t = 64 << 10
  static let marker = "=== Emulatte started the engine"

  private let descriptor: Int32
  private let watch: any DispatchSourceFileSystemObject

  /// Tests use `moved` to write between the copy and the release of its space.
  init(
    folder: URL, limit: off_t = EngineLog.rotationBytes,
    moved: @escaping @Sendable () -> Void = {}
  ) throws {
    let url = folder.appending(path: Self.name)
    let failure = PlayerError("Could not open \(Self.name). Check \(folder.path).")
    // O_APPEND keeps the engine writing at the new end after a rotation.
    let descriptor = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw failure }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == getuid(), info.st_nlink == 1, fchmod(descriptor, 0o600) == 0
    else {
      close(descriptor)
      throw failure
    }
    let space = LogSpace(descriptor: descriptor, url: url, limit: limit, moved: moved)
    space.startRun()
    // The blank line ends whatever the last run left unfinished.
    let start = Array("\n\(Self.marker) \(Date.now.ISO8601Format()) ===\n".utf8)
    _ = start.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    let watch = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: [.write, .extend],
      queue: DispatchQueue(label: "org.local.emulatte.engine-log"))
    watch.setEventHandler { space.trim() }
    watch.setCancelHandler { close(descriptor) }
    watch.activate()
    self.descriptor = descriptor
    self.watch = watch
  }

  deinit { watch.cancel() }

  /// A handle to give the engine.
  func handle() throws -> FileHandle {
    let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    guard copy >= 0 else {
      throw PlayerError("Emulatte couldn’t open \(Self.name) to record Android’s startup. Quit Emulatte and try again.")
    }
    return FileHandle(fileDescriptor: copy, closeOnDealloc: true)
  }

  /// The engine writes to the same append-only descriptor. Keep each entry
  /// in a single write and leave "error:" to the engine's refusal parser.
  private func record(_ detail: String) {
    let bytes = Array("\n[Emulatte] \(detail)\n".utf8)
    _ = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
  }

  /// Commands, paths and replies can hold private text. Record the category
  /// and system error number without copying any of that text.
  package func recordConnectionFailure(_ error: any Error) {
    if let failure = error as? EngineError {
      switch failure {
      case .invalidCommand: record("Invalid command")
      case .socketPathTooLong: record("Socket path too long")
      case .cannotConnect(_, let code): record("Connection failed (errno \(code))")
      case .untrustedPeer: record("Untrusted peer")
      case .rejected(let command, _):
        switch command {
        case "pause", "resume", "features": record("Request rejected (\(command))")
        default: record("Request rejected")
        }
      case .protocolViolation: record("Unexpected protocol line")
      case .disconnected: record("Peer disconnected")
      case .transport(let code): record("Transport failure (errno \(code))")
      case .noReply: record("Reply timed out")
      case .closed: record("Connection closed")
      }
    } else if let failure = error as? GuestError {
      switch failure {
      case .invalidReply: record("Invalid guest reply")
      case .transport(let code): record("Guest transport failure (errno \(code))")
      default: break
      }
    }
  }

  package func recordUpdateMismatch() {
    record("Guest fingerprint differs from the pending update")
  }

  func recordExit(_ status: Int32) {
    record(status == 70 ? "Exit status 70 (virtual CPU failure)" : "Exit status \(status)")
  }

  /// The engine's last "error:" line since this run started.
  public var lastError: String? {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { return nil }
    let start = max(0, info.st_size - Self.searchBytes)
    var bytes = [UInt8](repeating: 0, count: Int(info.st_size - start))
    let count = pread(descriptor, &bytes, bytes.count, start)
    guard count > 0 else { return nil }
    // Zeros are the hole in front of what is left. A line can start inside it.
    let tail = bytes.prefix(count).drop { $0 == 0 }
    return Self.lastError(
      in: String(decoding: tail, as: UTF8.self), cut: start > 0 || tail.count < count)
  }

  /// `cut` says the text starts partway through the log, so partway through a line.
  static func lastError(in tail: String, cut: Bool) -> String? {
    let lines = tail.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    for line in lines.dropFirst(cut ? 1 : 0).reversed() {
      // Anything above belongs to an earlier run.
      if line.hasPrefix(marker) { return nil }
      if line.hasPrefix("error:") { return String(line) }
    }
    return nil
  }
}

/// Keeps a log within its limit. `trim` runs on one queue, and `startRun` before
/// that queue has any work.
private final class LogSpace: @unchecked Sendable {
  private let descriptor: Int32
  private let old: URL
  private let limit: off_t
  private let moved: @Sendable () -> Void
  /// Where the lines still in the log begin. Before it is a hole.
  private var start: off_t = 0

  init(descriptor: Int32, url: URL, limit: off_t, moved: @escaping @Sendable () -> Void) {
    self.descriptor = descriptor
    old = url.deletingLastPathComponent().appending(path: EngineLog.oldName)
    self.limit = limit
    self.moved = moved
  }

  /// No engine writes yet, so a full log can move aside whole.
  func startRun() {
    if let size, size >= limit {
      let first = lseek(descriptor, 0, SEEK_DATA)
      if move(max(0, first)..<size) { ftruncate(descriptor, 0) }
    }
    reserve()
  }

  /// Leaves the newest lines alone, because the engine may be adding to them.
  func trim() {
    guard let size, size - start >= limit else { return }
    var volume = statfs()
    guard fstatfs(descriptor, &volume) == 0, volume.f_bsize > 0 else { return }
    let block = off_t(volume.f_bsize)
    let end = (size - min(EngineLog.searchBytes, limit / 2)) / block * block
    guard end > start, move(start..<end) else { return }
    moved()
    var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: start, fp_length: end - start)
    // A file system without holes keeps the whole log until the next run.
    guard fcntl(descriptor, F_PUNCHHOLE, &hole) == 0 else { return }
    start = end
    reserve()
  }

  private var size: off_t? {
    var info = stat()
    return fstat(descriptor, &info) == 0 ? info.st_size : nil
  }

  private func move(_ range: Range<off_t>) -> Bool {
    // First, because on a full volume its space is needed.
    unlink(old.path)
    let target = open(old.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard target >= 0 else { return false }
    defer { close(target) }
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    var offset = range.lowerBound
    // A hole reads as zeros, and `SEEK_DATA` may point in front of one.
    var inHole = true
    while offset < range.upperBound {
      let count = pread(
        descriptor, &buffer, min(buffer.count, Int(range.upperBound - offset)), offset)
      guard count > 0 else { return false }
      let first = inHole ? buffer[..<count].firstIndex { $0 != 0 } ?? count : 0
      if first < count { inHole = false }
      let written = buffer[first..<count].withUnsafeBytes { write(target, $0.baseAddress, $0.count) }
      guard written == count - first else { return false }
      offset += off_t(count)
    }
    return true
  }

  private func reserve() {
    var info = stat()
    guard fstat(descriptor, &info) == 0,
      info.st_blocks * 512 - (info.st_size - start) < EngineLog.reserveBytes
    else { return }
    var store = fstore_t(
      fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
      fst_length: EngineLog.reserveBytes, fst_bytesalloc: 0)
    _ = fcntl(descriptor, F_PREALLOCATE, &store)
  }
}

extension RuntimePlan {
  /// Save before teardown, including when Android immediately starts another engine.
  public func recordEngineExit(status: Int32, lastError: String?) {
    guard let instance else { return }
    log?.recordExit(status)
    DiagnosticsBundle.EngineExit(status: status, lastError: lastError, instance: instance)
      .save(in: instance)
  }
}
