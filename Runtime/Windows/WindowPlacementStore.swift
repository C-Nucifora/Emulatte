import Foundation
import RecordIO

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// The next launcher can start before the preferences service reflects this one's writes.
/// Keep the defaults for older versions and give each launcher its own atomic snapshot.
package final class WindowPlacementStore {
  private let key: String
  private let defaults: UserDefaults
  private let file: URL
  private let changes: AsyncStream<Data>.Continuation
  private let writer: Task<Void, Never>
  private var preservePreference: ((Any) -> Bool)?

  package init(
    appID: String, bundleID: String, support: URL, defaults: UserDefaults = .standard,
    preservePreference: ((Any) -> Bool)? = nil,
    beforeWrite: @escaping @Sendable (URL) throws -> Void = { _ in }
  ) {
    key = WindowStateKeys.placement(for: appID)
    self.defaults = defaults
    self.preservePreference = preservePreference
    let file = WindowStateKeys.placementFile(for: bundleID, in: support)
    self.file = file
    let (stream, changes) = AsyncStream.makeStream(
      of: Data.self, bufferingPolicy: .bufferingNewest(1))
    self.changes = changes
    writer = Task.detached {
      for await data in stream {
        do {
          try beforeWrite(file)
          try data.write(to: file, options: .atomic)
        } catch {
          RecordFile.logOnce("Could not save the window position.")
        }
      }
    }
  }

  deinit { changes.finish() }

  /// A missing launcher can still have a snapshot and a fallback in its
  /// preferences. Keep game controls and other unrelated choices.
  ///
  /// `isCurrent` is asked after every look at the disk and before every change.
  /// False ends this with an error.
  package static func forget(
    appID: String, bundleID: String, support: URL, defaults: UserDefaults,
    isCurrent: () -> Bool = { true }, trash: (URL) throws -> Void
  ) throws {
    let file = WindowStateKeys.placementFile(for: bundleID, in: support)
    var info = stat()
    if lstat(file.path, &info) == 0 {
      guard info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
      guard isCurrent() else { throw CancellationError() }
      try trash(file)
    } else if errno != ENOENT {
      throw CocoaError(.fileReadUnknown)
    }
    guard isCurrent() else { throw CancellationError() }
    defaults.removeObject(forKey: WindowStateKeys.placement(for: appID))
    defaults.removeObject(forKey: "NSWindow Frame " + WindowStateKeys.legacyFrame(for: bundleID))
  }

  package func load() -> WindowPlacement? {
    do {
      let data = try RecordFile.read(file, limit: RecordFile.small)
      return try RecordFile.smallValue(WindowPlacement.self, data: data)
    } catch POSIXError.ENOENT {
      // First launch or an older version with only a preference.
    } catch {
      RecordFile.logOnce("Could not read the window position file.")
    }
    guard let value = defaults.object(forKey: key) else { return nil }
    guard let data = value as? Data,
      let placement = try? RecordFile.smallValue(WindowPlacement.self, data: data)
    else {
      RecordFile.logOnce("Could not read the saved window position.")
      return nil
    }
    return placement
  }

  package func save(_ placement: WindowPlacement) {
    guard let data = try? JSONEncoder().encode(placement) else { return }
    if let preservePreference, let old = defaults.object(forKey: key) {
      let valid = (old as? Data).flatMap { try? RecordFile.smallValue(WindowPlacement.self, data: $0) }
      guard valid != nil || preservePreference(old) else { return }
    }
    preservePreference = nil
    defaults.set(data, forKey: key)
    changes.yield(data)
  }

  /// Closing the stream still delivers the last frame, even during a previous write.
  package func finish() -> Task<Void, Never> {
    changes.finish()
    return writer
  }
}
