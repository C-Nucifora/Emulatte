import Foundation

extension GuestClient {
  /// Serve only the directory the user picked. The host initiates the connection
  /// so no guest app can open a channel to an arbitrary Mac service.
  public func shareFolder(
    _ folder: URL, connected: @escaping @MainActor @Sendable () -> Void
  ) async throws {
    let socket = try GuestSocket()
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let result: Result<Void, Error> = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(
            returning: Result {
              let channel = FolderChannel(socket: socket)
              let files = try FolderAccess(folder: folder)
              try socket.connect(path: socketPath)
              try channel.attach(files.root)
              Task { @MainActor in
                if !socket.isCancelled { connected() }
              }
              while !socket.isCancelled {
                try autoreleasepool { try channel.serve(files) }
              }
            })
        }
      }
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

    func require<T>(_ value: T?) throws -> T {
      guard let value else { throw GuestError.invalidReply }
      return value
    }
  }

  private struct Reply: Encodable {
    let v = 1
    var ok = true
    var error: String?
    /// `busy` while another handle is replacing the file.
    var code: String?
    var entry: FolderAccess.Entry?
    var done: Bool?
    var child: Bool?
    var handle: String?
    var size: Int64?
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
      let busy = (error as? POSIXError)?.code == .EBUSY
      try send(
        Reply(
          ok: false, error: "The Mac could not complete the file operation.",
          code: busy ? "busy" : nil))
      return
    }
    switch answer {
    case .single(let reply):
      try send(reply)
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
      try files.sync(request.require(request.handle))
    case .close:
      try files.close(request.require(request.handle))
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
