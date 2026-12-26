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

  /// Something that belongs to the launcher is still there. Try again later.
  struct Leftover: Error {}

  /// Moves what belongs to one launcher, item by item, and then the folder if
  /// nothing else is in it. The Finder knows none of our locks and can change the
  /// folder at any time, so this never moves the folder with its contents, and it
  /// looks again before it reports success.
  ///
  /// `isCurrent` is asked right before each move. What it says can still change
  /// between that and the move. That gap can't be closed, but it costs at most
  /// one bundle, which goes to the Trash and not away.
  static func trash(
    in folder: URL, owns: (URL) throws -> Bool, isCurrent: () -> Bool, move: (URL) throws -> Void
  ) throws {
    let files = FileManager.default
    func owned() throws -> [URL] {
      try files.contentsOfDirectory(atPath: folder.path).sorted()
        .map { folder.appending(path: $0) }.filter(owns)
    }
    for item in try owned() {
      guard try owns(item) else { continue }
      guard isCurrent() else { throw CancellationError() }
      try move(item)
    }
    guard try owned().isEmpty else { throw Leftover() }
    removeIfEmpty(folder)
  }

  /// Leaves a folder that holds anything but the Finder's file.
  static func removeIfEmpty(_ folder: URL) {
    if (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [".DS_Store"] {
      removeFinderFile(in: folder)
    }
    rmdir(folder.path)
  }
}
