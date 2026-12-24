import Foundation

public struct GuestObbFile: Decodable, Equatable, Sendable {
  public let name: String
  public let size: UInt64
}

extension GuestClient {
  public func listObb(package: String) async throws -> [GuestObbFile] {
    let reply = try await call(Request(op: "obb.list", package: package))
    guard let files = reply.files,
      files.allSatisfy({ !$0.name.isEmpty && $0.size <= Int64.max })
    else { throw GuestError.invalidReply }
    return files
  }

  public func removeObb(package: String, name: String) async throws {
    _ = try await call(Request(op: "obb.remove", package: package, name: name))
  }

  /// Feed the uncompressed entry to the writer. Progress counts bytes sent on the socket.
  /// Wait for the return before treating the expansion as installed.
  public func importObb(
    package: String, name: String, size: UInt64,
    progress: @escaping @Sendable (UInt64) -> Void = { _ in },
    stream: @escaping @Sendable ((Data) throws -> Void) throws -> Void
  ) async throws {
    guard let length = Int64(exactly: size) else {
      throw PlayerError("The expansion size does not fit an Android file length.")
    }
    let files = GuestFiles(socketPath: socketPath)
    try await files.sendExpansion(package: package, name: name, size: length) { socket in
      var sent: UInt64 = 0
      var last: Data?
      try stream { data in
        guard !socket.isCancelled else { throw CancellationError() }
        guard !data.isEmpty else { return }
        guard last == nil, data.count <= size - sent else {
          throw PlayerError("The expansion exceeds its declared size.")
        }
        // The archive can still fail its checksum after delivering the last chunk.
        if data.count == size - sent {
          last = data
        } else {
          try socket.write(data)
          sent += UInt64(data.count)
          progress(sent)
        }
      }
      if let last {
        try socket.write(last)
        progress(size)
      } else if size != 0 {
        throw PlayerError("The expansion ended before its declared size.")
      }
    }
  }
}
