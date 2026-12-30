import APKInspector
import Foundation

public struct GuestObbFile: Decodable, Hashable, Sendable {
  public let name: String
  public let size: UInt64
  /// Older guests report only the logical length.
  let allocated: UInt64?
}

extension GuestClient {
  /// Reinstalling the APK hides a version change that the library hasn't seen yet.
  func checkedGameDataRetry(_ earlier: GameDataFailure?, for summary: PackageSummary) async
    -> GameDataFailure?
  {
    guard let earlier, !earlier.copied.isEmpty, !summary.obbFiles.isEmpty,
      let installed = try? await expansions(package: summary.packageName),
      installed.versionCode == summary.versionCode, installed.updated == earlier.updated
    else { return nil }
    return earlier
  }

  func installGameData(
    _ archive: PackageArchive, resuming earlier: GameDataFailure?,
    progress: @escaping @Sendable (UInt64) -> Void
  ) async throws {
    let summary = archive.summary
    let package = summary.packageName
    var confirmed = 0
    // Kept if this try fails before it can list the files.
    var copied = earlier?.copied ?? []
    var lastUpdate = earlier?.updated
    var current: String?
    progress(0)
    do {
      try Task.checkCancellation()
      let (existing, free, version, updated) = try await expansions(package: package)
      if let version, version != summary.versionCode { throw GuestError.gameDataChanged }
      lastUpdate = updated
      // Another archive can have left a file with this name and size and different contents.
      let present = Dictionary(existing.map { ($0.name, $0.size) }, uniquingKeysWith: min)
      let pending = summary.obbFiles.filter { file in
        earlier?.copied.contains(file.name) != true || present[file.name] != file.size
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
          package: package, name: file.name, size: file.size, versionCode: version, updated: updated,
          progress: { [completed] sent in progress(completed + sent) }
        ) { write in
          try archive.stream(file, write)
        }
        completed += file.size
        confirmed += 1
        copied.insert(file.name)
      }
    } catch GuestError.gameDataChanged {
      throw GameDataFailure(
        reason: .appChanged, confirmed: 0, total: summary.obbFiles.count, file: nil, copied: [])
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
        reason = error as? GameDataFailure.Reason ?? .failed
      }
      throw GameDataFailure(
        reason: reason, confirmed: confirmed, total: summary.obbFiles.count, file: current,
        copied: copied, updated: lastUpdate)
    }
  }

  /// Android checks each file again. This refuses a set that cannot fit before copying any of it.
  private static func requireRoom(
    for files: [OBBFile], replacing existing: [GuestObbFile], free: UInt64
  ) throws {
    // A sparse file can give back much less space than its length suggests.
    let old = Dictionary(
      existing.map { ($0.name, min($0.size, $0.allocated ?? $0.size)) }, uniquingKeysWith: min)
    var room = free
    for file in files {
      guard file.size <= room else {
        let needed = files.reduce(UInt64(0)) { $0 + $1.size }
        throw GameDataFailure.Reason.insufficientSpace(free: free, needed: needed)
      }
      room -= file.size
      // The file it replaces goes away once the copy is complete.
      room += min(old[file.name] ?? 0, UInt64.max - room)
    }
  }

  public func listObb(package: String) async throws -> [GuestObbFile] {
    try await expansions(package: package).files
  }

  /// Older guests can omit free space or the details of the installed app.
  private func expansions(package: String) async throws
    -> (files: [GuestObbFile], free: UInt64?, versionCode: Int64?, updated: Int64?)
  {
    let reply = try await call(Request(op: "obb.list", package: package))
    guard let files = reply.files,
      files.allSatisfy({ !$0.name.isEmpty && $0.size <= Int64.max })
    else { throw GuestError.invalidReply }
    return (files, reply.free, reply.versionCode, reply.updated)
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
    try await importObb(
      package: package, name: name, size: size, versionCode: nil, updated: nil,
      progress: progress, stream: stream)
  }

  private func importObb(
    package: String, name: String, size: UInt64, versionCode: Int64?, updated: Int64?,
    progress: @escaping @Sendable (UInt64) -> Void,
    stream: @escaping @Sendable ((Data) throws -> Void) throws -> Void
  ) async throws {
    guard let length = Int64(exactly: size) else {
      throw PlayerError("The expansion size does not fit an Android file length.")
    }
    let files = GuestFiles(route: route)
    try await files.sendExpansion(
      package: package, name: name, size: length, versionCode: versionCode, updated: updated
    ) { socket in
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
