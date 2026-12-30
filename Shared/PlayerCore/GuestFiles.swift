import APKInspector
import CoreServices
import Darwin
import EngineClient
import Foundation
import UniformTypeIdentifiers

public struct GuestFiles: Sendable {
  /// The guest copies in 1 MiB chunks too.
  private static let chunkSize = 1 << 20
  private let route: EngineRoute
  private let calls: FileCalls
  private let receiveLimit: @Sendable (URL) -> Int64?

  public init(route: EngineRoute) {
    self.init(route: route) { destination in
      FreeSpace.bytes(at: destination.deletingLastPathComponent())
        .map { GuestLimits.receivedBytes(free: Int64(clamping: $0)) }
    }
  }

  /// The calls that can fail while a file from Android is saved. Tests replace them.
  struct FileCalls: Sendable {
    var write: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
    var close: @Sendable (FileHandle) throws -> Void = { try $0.close() }
    /// These return an `errno`, or 0. `publish` never replaces a file.
    var publish: @Sendable (_ from: String, _ to: String) -> Int32 = {
      renamex_np($0, $1, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }
    var remove: @Sendable (String) -> Int32 = { unlink($0) == 0 ? 0 : errno }
  }

  /// `receiveLimit` returns nil if the volume doesn't say how much is free.
  init(
    route: EngineRoute, calls: FileCalls = FileCalls(),
    receiveLimit: @escaping @Sendable (URL) -> Int64?
  ) {
    self.route = route
    self.calls = calls
    self.receiveLimit = receiveLimit
  }

  /// The transfer failed, and its private partial file could not be deleted either.
  public struct UnfinishedFile: LocalizedError {
    public let file: URL
    public let cause: any Error

    public var advice: String {
      // Two folders can have the same name, so show the path.
      let folder = file.deletingLastPathComponent().path
      return
        "In the Finder, open “\(folder)” and look for “\(file.lastPathComponent)”. If you don’t see it, press Command-Shift-Period to show hidden files. Then move the file to the Trash."
    }

    public var errorDescription: String? {
      cause is CancellationError ? advice : "\(cause.localizedDescription) \(advice)"
    }
  }

  /// What the Android app says about the file. The size can be missing or wrong.
  public struct Offer: Sendable {
    public let name: String
    public let size: Int64?
  }

  /// Returns the name Android assigned in Downloads.
  public func send(_ source: URL) async throws -> String {
    try await send {
      let file = try Self.open(source)
      return (file, source.lastPathComponent, Self.contentType(of: source))
    }
  }

  /// Opens a file for reading, but never through a link.
  public static func open(_ source: URL) throws -> OwnedDescriptor {
    guard source.isFileURL else { throw PlayerError("Choose a file on this Mac.") }
    // O_NONBLOCK lets us inspect a FIFO without waiting for a writer.
    let fd = Darwin.open(source.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw fileError() }
    return OwnedDescriptor(fd)
  }

  /// Sends a file that a launcher opened. The name comes from the file itself.
  public func send(_ file: OwnedDescriptor) async throws -> String {
    try await send {
      var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
      guard fcntl(file.descriptor, F_GETPATH, &path) == 0 else { throw Self.fileError() }
      let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
      let name = URL(filePath: String(decoding: bytes, as: UTF8.self)).lastPathComponent
      return (file, name, Self.contentType(of: file, name))
    }
  }

  private func send(
    _ source: @escaping @Sendable () throws -> (OwnedDescriptor, String, UTType?)
  ) async throws -> String {
    try await withSocket { socket in
      let (input, size) = try await Self.io {
        let (file, name, type) = try source()
        guard let fd = file.take() else { throw GuestError.transport(EBADF) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.fileError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
          throw PlayerError("Choose a regular file to send to Android.")
        }
        try socket.connect(route)
        let request = Request(
          op: "file.import", name: name, size: info.st_size,
          modified: Self.captureTime(type, info))
        try request.write(to: socket)
        return (input, info.st_size)
      }

      let reply = try await Self.upload(socket) {
        try Self.stream(input, size: size, to: socket)
      }
      guard case .name(let name, _) = reply else { throw GuestError.invalidReply }
      return name
    }
  }

  /// When a photo or video was made, as far as the file knows. Nil for anything else.
  ///
  /// Android's galleries go by this time when a photo has no capture time of its own.
  /// When it has one, Android uses that, and the file's time helps it work out a
  /// missing time zone. But the file picker also hides whatever is older than 45 days
  /// from Recents. A document that somebody has just sent has to be there, however
  /// old it is, and so it gets the time of the transfer.
  ///
  /// An image or a movie of any format counts.
  private static func captureTime(_ type: UTType?, _ info: stat) -> Int64? {
    guard let type, type.conforms(to: .image) || type.conforms(to: .movie) else { return nil }
    return FileDate.milliseconds(
      seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
  }

  /// macOS decides what the file is.
  private static func contentType(of source: URL) -> UTType? {
    var file = source
    // A URL remembers what it was asked before.
    file.removeAllCachedResourceValues()
    return try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
  }

  /// The same for a file that a launcher opened. Asking macOS would go through its
  /// folder, which perhaps only the launcher may read.
  private static func contentType(of file: OwnedDescriptor, _ name: String) -> UTType? {
    let suffix = URL(filePath: name).pathExtension
    if !suffix.isEmpty { return UTType(filenameExtension: suffix) }
    // The Finder's information starts with the four letters of the type.
    var info = [UInt8](repeating: 0, count: 32)
    guard fgetxattr(file.descriptor, "com.apple.FinderInfo", &info, info.count, 0, 0) >= 4 else {
      return nil
    }
    let code = String(decoding: info.prefix(4), as: UTF8.self)
    return UTType(tag: code, tagClass: UTTagClass(rawValue: "com.apple.ostype"), conformingTo: nil)
  }

  func sendExpansion(
    package: String, name: String, size: Int64, versionCode: Int64?, updated: Int64?,
    write: @escaping @Sendable (GuestSocket) throws -> Void
  ) async throws {
    try await withSocket { socket in
      try await Self.io {
        // With an empty entry the header alone can publish the file.
        if size == 0 { try write(socket) }
        try socket.connect(route)
        try Request(
          op: "obb.import", package: package, name: name, size: size,
          versionCode: versionCode, updated: updated
        ).write(to: socket)
      }
      let reply = try await Self.upload(socket) {
        if size > 0 { try write(socket) }
      }
      guard case .complete = reply else { throw GuestError.invalidReply }
    }
  }

  private static func upload(
    _ socket: GuestSocket, write: @escaping @Sendable () throws -> Void
  ) async throws -> Reply {
    // Read concurrently so a rejection can interrupt a blocked write.
    async let receipt = io {
      defer { socket.cancel() }
      return try reply(socket)
    }
    do {
      try await io(write)
    } catch {
      try Task.checkCancellation()
      if error is GuestError || socket.isCancelled {
        // A broken pipe may arrive before the reader finishes decoding the rejection.
        _ = try await receipt
        throw GuestError.invalidReply
      }
      socket.cancel()
      throw error
    }
    return try await receipt
  }

  /// Keep this in memory until both the stream and the final reply are complete.
  func diagnosticLog() async throws -> String {
    try await withSocket { socket in
      try await Self.io {
        try socket.connect(route)
        try Request(op: "diagnostics.log").write(to: socket)
        guard case .complete = try Self.reply(socket) else { throw GuestError.invalidReply }
        var data = Data()
        while true {
          let count = try Self.length(socket)
          if count == 0 { break }
          guard count <= 32 * 1024, count <= DiagnosticsBundle.logBytes - data.count else {
            throw GuestError.invalidReply
          }
          data.append(try socket.read(count))
        }
        guard case .complete = try Self.reply(socket), data.last == 10,
          let text = String(validating: data, as: UTF8.self)
        else { throw GuestError.invalidReply }
        return text
      }
    }
  }

  /// Either picker can cancel. The guest supplies a suggestion only, never a Mac path.
  public func receive(
    destination: @escaping @MainActor @Sendable (String) async -> URL?
  ) async throws -> URL? {
    try await receive(progress: { _ in }) { await destination($0.name) }
  }

  /// `progress` gets the total number of bytes received so far.
  public func receive(
    progress: @escaping @Sendable (Int64) -> Void,
    destination: @escaping @MainActor @Sendable (Offer) async -> URL?
  ) async throws -> URL? {
    try await withSocket { socket in
      let offer = try await Self.io { () -> Offer? in
        try socket.connect(route)
        try Request(op: "file.export").write(to: socket)
        switch try Self.reply(socket) {
        case .cancelled: return nil
        case .name(let name, let size): return Offer(name: Self.suggestedName(name), size: size)
        case .complete: throw GuestError.invalidReply
        }
      }
      guard let offer else { return nil }
      let selected = await destination(offer)
      try Task.checkCancellation()
      guard let selected else { return nil }
      return try await Self.io {
        let limit = receiveLimit(selected)
        // Without either number, an app that never stops sending could fill the disk.
        guard let cap = limit ?? offer.size else {
          throw PlayerError(
            "Emulatte couldn’t check the available space here. Android didn’t report the file size. Choose another location."
          )
        }
        let tooLarge = limit.map(Self.tooLarge) ?? PlayerError(
          "The file is larger than Android reported. Emulatte couldn’t check the available space here. Choose another location."
        )
        guard offer.size ?? 0 <= cap else { throw tooLarge }
        do {
          try save(
            from: socket, to: selected, limit: limit, cap: cap, tooLarge: tooLarge,
            progress: progress)
        } catch let unfinished as UnfinishedFile {
          throw UnfinishedFile(file: unfinished.file, cause: Self.explaining(unfinished.cause))
        } catch {
          throw Self.explaining(error)
        }
        return selected
      }
    }
  }

  private func withSocket<T: Sendable>(_ body: (GuestSocket) async throws -> T) async throws -> T {
    try Task.checkCancellation()
    let socket = GuestSocket()
    return try await withTaskCancellationHandler {
      defer { socket.cancel() }
      return try await body(socket)
    } onCancel: {
      socket.cancel()
    }
  }

  private static func io<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    let result = await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: Result { try work() })
      }
    }
    // The person has to learn about a file that stayed behind, also after they cancelled.
    if case .failure(let error) = result, error is UnfinishedFile { throw error }
    try Task.checkCancellation()
    return try result.get()
  }

  private static func stream(_ input: FileHandle, size: Int64, to socket: GuestSocket) throws {
    defer { try? input.close() }
    var remaining = size
    while remaining > 0 {
      guard !socket.isCancelled else { throw CancellationError() }
      // FileHandle otherwise retains the chunks until the dispatch block ends.
      try autoreleasepool {
        let count = min(Int(remaining), chunkSize)
        guard let bytes = try input.read(upToCount: count), !bytes.isEmpty else {
          throw PlayerError("The file ended before its declared size.")
        }
        try socket.write(bytes)
        remaining -= Int64(bytes.count)
      }
    }
  }

  /// The limit is no promise. Other programs use the disk too, and a full one can still report
  /// free space.
  private static func explaining(_ error: any Error) -> any Error {
    guard FullDisk.isCause(of: error) else { return error }
    return PlayerError(
      "There isn’t enough space available on this disk. Free up space or choose another disk, then try again."
    )
  }

  private static func tooLarge(_ limit: Int64) -> PlayerError {
    let size = ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)
    return PlayerError(
      "The file is larger than the \(size) this disk has room for. Free up space or choose another disk."
    )
  }

  /// An Android app can supply the bytes, and it does not have to stop. The guest gets `limit`
  /// only if it comes from the free space, because it blames that when it stops there.
  private func save(
    from socket: GuestSocket, to destination: URL, limit: Int64?, cap: Int64,
    tooLarge: PlayerError, progress: (Int64) -> Void
  ) throws {
    guard destination.isFileURL else { throw PlayerError("Choose a location on this Mac.") }
    let exists = PlayerError("A file with that name already exists. Choose another name.")
    var info = stat()
    guard lstat(destination.path, &info) != 0 else { throw exists }
    guard errno == ENOENT else { throw Self.fileError() }

    // Keep the partial file private and on the destination volume. RENAME_EXCL
    // also protects a file created while the transfer is in progress.
    var stage = destination.deletingLastPathComponent().appending(
      path: ".\(UUID().uuidString)", directoryHint: .notDirectory)
    let fd = Darwin.open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Self.fileError() }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      var values = URLResourceValues()
      values.quarantineProperties = [
        kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String
      ]
      try stage.setResourceValues(values)
      try Request(op: "file.accept", limit: limit).write(to: socket)
      var received: Int64 = 0
      while true {
        let count = try Self.length(socket)
        if count == 0 { break }
        guard count <= Self.chunkSize else { throw GuestError.invalidReply }
        guard Int64(count) <= cap - received else { throw tooLarge }
        try autoreleasepool { try calls.write(output, socket.read(count)) }
        received += Int64(count)
        progress(received)
      }
      guard case .complete = try Self.reply(socket) else { throw GuestError.invalidReply }
      try calls.close(output)
      stage.removeCachedResourceValue(forKey: .quarantinePropertiesKey)
      let saved = try stage.resourceValues(forKeys: [.quarantinePropertiesKey])
      guard saved.quarantineProperties != nil else {
        throw PlayerError("This location can't quarantine the file. Choose another location.")
      }
      guard !socket.isCancelled else { throw CancellationError() }
      let code = calls.publish(stage.path, destination.path)
      guard code == 0 else { throw code == EEXIST ? exists : Self.fileError(code) }
    } catch {
      try? output.close()
      let code = calls.remove(stage.path)
      guard code == 0 || code == ENOENT else { throw UnfinishedFile(file: stage, cause: error) }
      throw error
    }
  }

  private static func fileError(_ code: Int32 = errno) -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
  }

  private static func suggestedName(_ name: String) -> String {
    var leaf = name.unicodeScalars[...]
    if let separator = leaf.lastIndex(where: { $0 == "/" || $0 == "\\" || $0 == ":" }) {
      leaf = leaf[leaf.index(after: separator)...]
    }
    var safe = ""
    var flagEnd = leaf.startIndex
    for index in leaf.indices {
      let scalar = leaf[index]
      // Subdivision flags use a black flag followed by region tags and a terminator.
      if scalar == "\u{1F3F4}" {
        let tags = leaf[leaf.index(after: index)...].prefix {
          (0xE0061...0xE007A).contains($0.value) || (0xE0030...0xE0039).contains($0.value)
        }
        if !tags.isEmpty, leaf[tags.endIndex...].first == "\u{E007F}" {
          flagEnd = leaf.index(after: tags.endIndex)
        }
      }
      switch scalar.properties.generalCategory {
      // Keep joiners used in spelling and emoji, and tags only inside a complete flag.
      case .format where index >= flagEnd && !scalar.properties.isJoinControl: continue
      case .control, .lineSeparator, .paragraphSeparator: continue
      default: safe.unicodeScalars.append(scalar)
      }
      if safe.utf8.count > NAME_MAX { return "Android File" }
    }
    let trim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".\u{200C}\u{200D}"))
    safe = safe.trimmingCharacters(in: trim)
    return safe.isEmpty ? "Android File" : safe
  }

  private struct Request: Encodable {
    let v = 1
    let op: String
    var package: String?
    var name: String?
    var size: Int64?
    var versionCode: Int64?
    var updated: Int64?
    var modified: Int64?
    var limit: Int64?

    func write(to socket: GuestSocket) throws {
      let data = try JSONEncoder().encode(self)
      guard data.count <= 1 << 20 else {
        throw PlayerError("The request exceeds the guest's 1 MiB limit.")
      }
      var count = UInt32(data.count).bigEndian
      try socket.write(withUnsafeBytes(of: &count) { Data($0) })
      try socket.write(data)
    }
  }

  private enum Reply {
    case name(String, size: Int64?)
    case cancelled
    case complete
  }

  private struct Frame: Decodable {
    let v: Int
    let ok: Bool
    let error: String?
    let code: String?
    let name: String?
    let size: Int64?
    let cancelled: Bool?
  }

  private static func length(_ socket: GuestSocket) throws -> Int {
    try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
  }

  private static func reply(_ socket: GuestSocket) throws -> Reply {
    let count = try length(socket)
    guard (1...16 << 20).contains(count) else { throw GuestError.invalidReply }
    let body = try socket.read(count)
    // JSONDecoder also accepts UTF-16 and UTF-32. The wire format is UTF-8 only.
    guard !body.contains(0), String(validating: body, as: UTF8.self) != nil,
      let frame = try? CheckedJSON(body, bytes: 16 << 20).decode(Frame.self), frame.v == 1
    else { throw GuestError.invalidReply }
    switch (frame.ok, frame.error, frame.name, frame.cancelled) {
    case (false, let error?, nil, nil) where !error.isEmpty:
      throw GuestError.rejection(error, code: frame.code)
    case (true, nil, let name?, nil) where !name.isEmpty:
      return .name(name, size: frame.size.flatMap { $0 >= 0 ? $0 : nil })
    case (true, nil, nil, true): return .cancelled
    case (true, nil, nil, nil): return .complete
    default: throw GuestError.invalidReply
    }
  }
}
