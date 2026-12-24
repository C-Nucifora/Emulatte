import APKInspector
import Foundation

public struct GuestObbFile: Decodable, Hashable, Sendable {
  public let name: String
  public let size: UInt64
}

/// Android has confirmed the APK install. A lost reply can leave the last rename unconfirmed.
public struct GameDataFailure: LocalizedError, Sendable {
  public enum Reason: Equatable, Sendable {
    case unsupported
    case needsPermission
    case needsRestart
    case cancelled
    case failed(String)
  }

  public let reason: Reason
  public let confirmed: Int
  public let total: Int
  public let file: String?
  /// Names that this archive has copied. Only these can be skipped by a retry.
  let copied: Set<String>

  public var errorDescription: String? {
    let detail: String
    switch reason {
    case .unsupported:
      detail = "This Android image cannot copy game data. Update the image."
    case .needsPermission:
      detail = """
        Android needs permission to copy game data. In Emulatte Guest Service settings, \
        open Install unknown apps and allow this source. Then restart Android.
        """
    case .needsRestart:
      detail = "Android was not ready to copy game data when it started. Restart Android."
    case .cancelled:
      detail = "You cancelled the game data transfer."
    case .failed(let message):
      detail = message
    }
    let state: String
    if let file {
      let count = total > 1 ? "Android confirmed \(confirmed) of \(total) game data files. " : ""
      state = "\(count)Could not confirm \(file)."
    } else {
      state = "No game data was copied."
    }
    return """
      The app is installed. \(state) \(detail) \
      Click Install again to retry. Files that were already copied will be skipped.
      """
  }
}

extension GuestClient {
  func installGameData(
    _ archive: PackageArchive, resuming earlier: GameDataFailure?,
    progress: @escaping @Sendable (UInt64) -> Void
  ) async throws {
    let summary = archive.summary
    let package = summary.packageName
    var confirmed = 0
    // Kept if this try fails before it can list the files.
    var copied = earlier?.copied ?? []
    var current: String?
    progress(0)
    do {
      try Task.checkCancellation()
      let (existing, free) = try await expansions(package: package)
      // Another archive can have left a file with this name and size and different contents.
      let present = Set(existing.filter { earlier?.copied.contains($0.name) == true })
      let pending = summary.obbFiles.filter { file in
        !present.contains(GuestObbFile(name: file.name, size: file.size))
      }
      copied = Set(summary.obbFiles.map(\.name)).subtracting(pending.map(\.name))
      if let free { try Self.requireRoom(for: pending, replacing: existing, free: free) }
      confirmed = summary.obbFiles.count - pending.count
      var completed = summary.obbBytes - pending.reduce(UInt64(0)) { $0 + $1.size }
      if completed > 0 { progress(completed) }
      for file in pending {
        current = file.name
        try Task.checkCancellation()
        try await importObb(
          package: package, name: file.name, size: file.size,
          progress: { [completed] sent in progress(completed + sent) }
        ) { write in
          try archive.stream(file, write)
        }
        completed += file.size
        confirmed += 1
        copied.insert(file.name)
      }
    } catch {
      let reason: GameDataFailure.Reason
      if error is CancellationError || Task.isCancelled {
        reason = .cancelled
      } else if case GuestError.rejected(let message) = error,
        message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "unknown operation"
      {
        reason = .unsupported
      } else if case GuestError.gameDataRefused = error {
        reason = .needsPermission
      } else if case GuestError.gameDataNeedsRestart = error {
        reason = .needsRestart
      } else if case GuestError.rejected(let message) = error,
        // Older guests send this without a code.
        message.contains("Allow Emulatte Guest Service to install unknown apps")
      {
        reason = .needsPermission
      } else {
        reason = .failed(error.localizedDescription)
      }
      throw GameDataFailure(
        reason: reason, confirmed: confirmed, total: summary.obbFiles.count, file: current,
        copied: copied)
    }
  }

  /// Android checks each file again. This refuses a set that cannot fit before copying any of it.
  private static func requireRoom(
    for files: [OBBFile], replacing existing: [GuestObbFile], free: UInt64
  ) throws {
    let old = Dictionary(existing.map { ($0.name, $0.size) }, uniquingKeysWith: min)
    var room = free
    for file in files {
      guard file.size <= room else {
        let needed = files.reduce(UInt64(0)) { $0 + $1.size }
        let sizes = [free, needed].map {
          ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file)
        }
        throw PlayerError(
          "Android has \(sizes[0]) free for game data, and this needs \(sizes[1]).")
      }
      room -= file.size
      // The file it replaces goes away once the copy is complete.
      room += min(old[file.name] ?? 0, UInt64.max - room)
    }
  }

  public func listObb(package: String) async throws -> [GuestObbFile] {
    try await expansions(package: package).files
  }

  /// Older guests do not say how much space is free.
  private func expansions(package: String) async throws -> (files: [GuestObbFile], free: UInt64?) {
    let reply = try await call(Request(op: "obb.list", package: package))
    guard let files = reply.files,
      files.allSatisfy({ !$0.name.isEmpty && $0.size <= Int64.max })
    else { throw GuestError.invalidReply }
    return (files, reply.free)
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
