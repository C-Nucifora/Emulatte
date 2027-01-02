import EngineClient
import Foundation

extension GuestClient {
  /// Both paths belong to the Mac. Neither goes back to the Android app.
  public struct SaveWarning: Sendable {
    enum Reason: Sendable {
      case unconfirmed(edited: Bool)
      case macEdit
      case cleanup
      case swapUnavailable
      case conflict
    }

    public let file: URL
    public let location: FolderRecoveryLocation?
    let reason: Reason

    public var original: URL? {
      if case .conflict = reason { return nil }
      return location?.url
    }

    public var recoveryURL: URL? { location?.url }

    public var title: String {
      switch reason {
      case .unconfirmed: "Android didn’t confirm a shared file save"
      case .macEdit: "A Mac app may have edited the previous version"
      case .cleanup: "Emulatte couldn’t remove the previous version"
      case .swapUnavailable: "Android couldn’t replace a shared file"
      case .conflict: "The shared file changed during the save"
      }
    }

    public var message: String {
      var detail: String
      switch reason {
      case .unconfirmed(let edited):
        detail =
          "Your Mac saved “\(file.path)”, but Android didn’t confirm the save. Check the file before saving again."
        if edited, original != nil {
          detail += "\n\nCheck the previous version for later edits from a Mac app."
        }
      case .macEdit:
        detail =
          "Android saved “\(file.path)”. The previous version may contain changes from a Mac app."
      case .cleanup:
        detail =
          "Android saved “\(file.path)”. The previous version is still in temporary storage."
      case .swapUnavailable:
        return """
          The drive couldn’t swap “\(file.path)” with the new file in one step. \
          Emulatte left the shared file in place. Save your changes under a new name in Android.
          """
      case .conflict:
        detail =
          "Check “\(file.path)” before saving again. It may already contain the Android changes."
        guard let folder = location?.url else {
          return "\(detail)\n\nEmulatte couldn’t locate the temporary folder."
        }
        return """
          \(detail)

          Check this temporary folder for another version. Move any files you want to keep now.
          \(folder.path)
          """
      }
      guard let original else {
        return "\(detail)\n\nEmulatte couldn’t keep the previous version."
      }
      return """
        \(detail)

        To keep the previous version, move it out of temporary storage now.
        \(original.path)
        """
    }
  }

  /// The replacement is already visible on the Mac. Never retry or roll it back
  /// here, as another editor may have changed the file in the meantime.
  public struct UnconfirmedSave: LocalizedError {
    public let warning: SaveWarning
    public var file: URL { warning.file }
    public var original: URL? { warning.original }
    public var errorDescription: String? { warning.message }

    init(file: URL, original: FolderRecoveryLocation?, edited: Bool = false) {
      warning = SaveWarning(file: file, location: original, reason: .unconfirmed(edited: edited))
    }
  }

  /// Serve only the directory the user picked. The host initiates the connection
  /// so no guest app can open a channel to an arbitrary Mac service.
  public func shareFolder(
    _ folder: URL,
    onSaveWarning: @escaping @MainActor @Sendable (SaveWarning) -> Void = { _ in },
    onAvailabilityChange: (@MainActor @Sendable (Bool) -> Void)? = nil,
    connected: @escaping @MainActor @Sendable () -> Void
  ) async throws {
    try await shareFolder(
      open: { _ in try FolderAccess(folder: folder) }, onSaveWarning: onSaveWarning,
      onAvailabilityChange: onAvailabilityChange, connected: connected)
  }

  func shareFolder(
    open: @escaping @Sendable (GuestSocket) throws -> FolderAccess,
    onSaveWarning: @escaping @MainActor @Sendable (SaveWarning) -> Void,
    onAvailabilityChange: (@MainActor @Sendable (Bool) -> Void)? = nil,
    connected: @escaping @MainActor @Sendable () -> Void
  ) async throws {
    let socket = GuestSocket()
    // The blocking worker doesn't inherit the caller's deadline scheduler.
    let schedule = QueueDeadline.schedule
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let result: Result<Void, Error> = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          let outcome = Result {
            let channel = FolderChannel(
              socket: socket, receiptTimeout: replyTimeout, onSaveWarning: onSaveWarning)
            let files = try open(socket)
            try socket.connect(route)
            try channel.attach(files.root)
            DispatchQueue.main.async {
              if !socket.isCancelled { connected() }
            }
            let watches = onAvailabilityChange.map(files.watchRoot) ?? []
            defer { for watch in watches { watch.cancel() } }
            try QueueDeadline.$schedule.withValue(schedule) {
              while !socket.isCancelled {
                try autoreleasepool { try channel.serve(files) }
              }
            }
          }
          // Deliver every warning before Quit can see the last file task finish.
          DispatchQueue.main.async { continuation.resume(returning: outcome) }
        }
      }
      // Stop Sharing can interrupt a reply after the file has changed.
      if case .failure(let error) = result, error is UnconfirmedSave { throw error }
      try Task.checkCancellation()
      try result.get()
    } onCancel: {
      socket.cancel()
    }
  }
}

/// The Android provider serializes requests and the Mac keeps every descriptor
/// on this worker. Access ends when the worker drops FolderAccess.
private struct FolderChannel {
  let socket: GuestSocket
  let receiptTimeout: Duration
  let onSaveWarning: @MainActor @Sendable (GuestClient.SaveWarning) -> Void
  /// The guest protocol's largest read or write, 1 MiB.
  private static let maximumChunk = 1 << 20

  private struct Attachment: Encodable {
    let v = 1
    let op = "folder.attach"
    let root: FolderAccess.Entry
  }

  private struct Acknowledgement: Decodable {
    let v: Int
    let ok: Bool
    let error: String?
  }

  private struct Command: Decodable {
    enum Op: String, Decodable {
      case stat, list, child, create, open, prepare, truncate, size, read, write, sync,
        close, abandon
    }
    let v: Int
    let op: Op
    let id: String?
    let parent: String?
    let handle: String?
    let name: String?
    let mode: String?
    let directory: Bool?
    let size: Int?
    let offset: Int64?
    let confirm: Bool?

    func require<T>(_ value: T?) throws -> T {
      guard let value else { throw GuestError.invalidReply }
      return value
    }
  }

  private struct Reply: Encodable {
    let v = 1
    var ok = true
    var error: String?
    /// A reason Android can act on without receiving a Mac path.
    var code: String?
    var entry: FolderAccess.Entry?
    var done: Bool?
    var child: Bool?
    var handle: String?
    var size: Int64?
    var receipt: String?
  }

  private struct SaveReceipt: Decodable {
    let v: Int
    let receipt: String
    let op: String?
  }

  func attach(_ root: FolderAccess.Entry) throws {
    try send(Attachment(root: root))
    let response: Acknowledgement = try receive()
    guard response.v == 1 else { throw GuestError.invalidReply }
    guard response.ok, response.error == nil else {
      throw PlayerError("Unlock Android and check that the guest supports sharing a folder.")
    }
  }

  func serve(_ files: FolderAccess) throws {
    let request: Command = try receive()
    guard request.v == 1 else { throw GuestError.invalidReply }
    var payload: Data?
    if request.op == .read || request.op == .write {
      guard let size = request.size, (1...Self.maximumChunk).contains(size),
        let offset = request.offset, offset >= 0, offset <= Int64.max - Int64(size)
      else { throw GuestError.invalidReply }
      if request.op == .write { payload = try socket.read(size) }
    }
    guard !socket.isCancelled else { throw CancellationError() }
    // Keep file errors separate from socket errors. Once part of a reply
    // is on the wire, trying to send a second reply would corrupt the stream.
    let answer: Answer
    do {
      answer = try perform(request, payload: payload, files: files)
    } catch let error as GuestError {
      throw error
    } catch {
      var code: String?
      if let conflict = error as? FolderAccess.SaveConflict {
        let warning = GuestClient.SaveWarning(
          file: conflict.file, location: conflict.folder, reason: .conflict)
        // The error reply can fail too. Queue the warning before touching the socket.
        DispatchQueue.main.async { onSaveWarning(warning) }
      } else if let refused = error as? FolderAccess.SwapUnavailable {
        code = "swapUnavailable"
        let warning = GuestClient.SaveWarning(
          file: refused.file, location: nil, reason: .swapUnavailable)
        DispatchQueue.main.async { onSaveWarning(warning) }
      } else if (error as? POSIXError)?.code == .EBUSY {
        code = "busy"
      }
      try send(Reply(ok: false, error: "The Mac could not complete the file operation.", code: code))
      return
    }
    switch answer {
    case .single(let reply):
      try send(reply)
    case .saved(let replacement):
      // A successful socket write alone doesn't tell us that Android read the reply.
      let receipt = request.confirm == true ? UUID().uuidString : nil
      do {
        // An idle share can wait indefinitely. A published save needs an answer.
        let deadline = socket.expire(after: receipt == nil ? nil : receiptTimeout)
        defer { deadline?.cancel() }
        try send(Reply(receipt: receipt))
        if let receipt {
          let confirmation: SaveReceipt = try receive()
          guard confirmation.v == 1, confirmation.op == nil, confirmation.receipt == receipt else {
            throw GuestError.invalidReply
          }
        }
      } catch {
        let previous = replacement.finish(.lost)
        throw GuestClient.UnconfirmedSave(
          file: replacement.file, original: previous?.location, edited: previous?.edited == true)
      }
      if let previous = replacement.finish(.delivered) {
        let warning = GuestClient.SaveWarning(
          file: replacement.file, location: previous.location,
          reason: previous.edited ? .macEdit : .cleanup)
        DispatchQueue.main.async { onSaveWarning(warning) }
      }
    case .listing(let children):
      for entry in children {
        try autoreleasepool { try send(Reply(entry: entry)) }
      }
      try send(Reply(done: true))
    case .bytes(let data):
      try send(Reply(size: Int64(data.count)))
      try socket.write(data)
    }
  }

  private enum Answer {
    case single(Reply)
    case saved(FolderAccess.Replacement)
    case listing([FolderAccess.Entry])
    case bytes(Data)
  }

  private func perform(_ request: Command, payload: Data?, files: FolderAccess) throws -> Answer {
    switch request.op {
    case .stat:
      return .single(Reply(entry: try files.stat(request.require(request.id))))
    case .list:
      return .listing(try files.list(request.require(request.id)))
    case .child:
      return .single(
        Reply(
          child: try files.child(
            request.require(request.id), of: request.require(request.parent))))
    case .create:
      return .single(
        Reply(
          entry: try files.create(
            parent: request.require(request.parent), name: request.require(request.name),
            directory: request.require(request.directory))))
    case .open, .prepare:
      return .single(
        Reply(
          handle: try files.open(
            request.require(request.id), mode: request.require(request.mode),
            prepareTruncate: request.op == .prepare)))
    case .truncate:
      try files.truncate(request.require(request.handle)) { socket.isCancelled }
    case .size:
      return .single(Reply(size: try files.size(request.require(request.handle))))
    case .read:
      return .bytes(
        try files.read(
          request.require(request.handle), offset: request.require(request.offset),
          size: request.require(request.size)))
    case .write:
      let written = try files.write(
        request.require(request.handle), offset: request.require(request.offset),
        data: request.require(payload))
      return .single(Reply(size: Int64(written)))
    case .sync:
      if let replacement = try files.sync(request.require(request.handle)) {
        return .saved(replacement)
      }
    case .close:
      if let replacement = try files.close(request.require(request.handle)) {
        return .saved(replacement)
      }
    case .abandon:
      try files.abandon(request.require(request.handle))
    }
    return .single(Reply())
  }

  private func receive<T: Decodable>() throws -> T {
    let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...Self.maximumChunk).contains(count) else { throw GuestError.invalidReply }
    let data = try socket.read(count)
    guard !data.contains(0), String(validating: data, as: UTF8.self) != nil,
      let value = try? CheckedJSON(data, bytes: Self.maximumChunk).decode(T.self)
    else { throw GuestError.invalidReply }
    return value
  }

  private func send<T: Encodable>(_ value: T) throws {
    let data = try JSONEncoder().encode(value)
    guard data.count <= Self.maximumChunk else { throw GuestError.invalidReply }
    var count = UInt32(data.count).bigEndian
    try socket.write(withUnsafeBytes(of: &count) { Data($0) })
    try socket.write(data)
  }
}
