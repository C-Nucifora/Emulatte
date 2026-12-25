import Darwin
import Foundation

/// The engine's standard error and output, in engine.log in the instance folder.
/// An app opened from Finder would otherwise lose the reason a start failed.
///
/// The engine writes to the file itself and not through a pipe to the app. It has
/// to go on writing while it shuts Android down after the app has gone, and a
/// write that fails ends it.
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

  init(folder: URL, limit: off_t = EngineLog.rotationBytes) throws {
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
    Self.rotate(descriptor, at: url, limit: limit)
    Self.reserve(descriptor)
    // The blank line ends whatever the last run left unfinished.
    let start = Array("\n\(Self.marker) \(Date.now.ISO8601Format()) ===\n".utf8)
    _ = start.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    let watch = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: [.write, .extend],
      queue: DispatchQueue(label: "org.local.emulatte.engine-log"))
    watch.setEventHandler { EngineLog.rotate(descriptor, at: url, limit: limit) }
    watch.setCancelHandler { close(descriptor) }
    watch.activate()
    self.descriptor = descriptor
    self.watch = watch
  }

  deinit { watch.cancel() }

  /// A handle to give the engine.
  func handle() throws -> FileHandle {
    let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
    guard copy >= 0 else { throw PlayerError("Could not open \(Self.name) for the engine.") }
    return FileHandle(fileDescriptor: copy, closeOnDealloc: true)
  }

  /// The engine's last "error:" line since this run started.
  public var lastError: String? {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { return nil }
    let start = max(0, info.st_size - Self.searchBytes)
    var bytes = [UInt8](repeating: 0, count: Int(info.st_size - start))
    let count = pread(descriptor, &bytes, bytes.count, start)
    guard count > 0 else { return nil }
    return Self.lastError(in: String(decoding: bytes.prefix(count), as: UTF8.self), cut: start > 0)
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

  /// Moves a full log aside and leaves the open descriptor on an empty file.
  private static func rotate(_ descriptor: Int32, at url: URL, limit: off_t) {
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_size >= limit else { return }
    let old = url.deletingLastPathComponent().appending(path: oldName)
    unlink(old.path)
    // A clone takes no new space. Other file systems need a real copy.
    guard fclonefileat(descriptor, AT_FDCWD, old.path, 0) == 0
      || (try? FileManager.default.copyItem(at: url, to: old)) != nil
    else { return }
    ftruncate(descriptor, 0)
    reserve(descriptor)
  }

  private static func reserve(_ descriptor: Int32) {
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_blocks * 512 - info.st_size < reserveBytes
    else { return }
    var store = fstore_t(
      fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
      fst_length: reserveBytes, fst_bytesalloc: 0)
    _ = fcntl(descriptor, F_PREALLOCATE, &store)
  }
}

extension RuntimePlan {
  /// Save before teardown, including when Android immediately starts another engine.
  public func recordEngineExit(status: Int32, lastError: String?) {
    guard let instance else { return }
    DiagnosticsBundle.EngineExit(status: status, lastError: lastError, instance: instance)
      .save(in: instance)
  }
}
