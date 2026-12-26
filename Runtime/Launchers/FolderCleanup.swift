import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

enum FolderCleanup {
  /// Removes the Finder's own file. `unlink` refuses a folder, so whatever else
  /// has that name keeps its contents.
  @discardableResult
  static func removeFinderFile(in folder: URL) -> Bool {
    unlink(folder.appending(path: ".DS_Store").path) == 0
  }

  /// Asks again before each move, because whatever made these left over can have
  /// come back since they were chosen.
  static func trash(_ items: [URL], isCurrent: () -> Bool, move: (URL) throws -> Void) throws {
    for item in items {
      guard isCurrent() else { throw CancellationError() }
      try move(item)
    }
  }

  /// Leaves a folder that holds anything but the Finder's file.
  static func removeIfEmpty(_ folder: URL) {
    if (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [".DS_Store"] {
      removeFinderFile(in: folder)
    }
    rmdir(folder.path)
  }
}
