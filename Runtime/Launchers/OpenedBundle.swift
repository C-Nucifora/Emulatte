import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// The bundle that a person opened. Another one can take its path later, so this
/// also remembers which folder on disk it was.
public struct OpenedBundle: Equatable, Sendable {
  private struct Directory: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
  }

  public let url: URL
  private let folder: Directory
  private let contents: Directory?

  /// Nil if there is no folder at `url`. A link doesn't count.
  public init?(_ url: URL) {
    var status = stat()
    guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
    self.url = url
    folder = Directory(device: status.st_dev, inode: status.st_ino)
    // Rebuilding a launcher replaces Contents but keeps the folder for Dock pins.
    if lstat(url.appending(path: "Contents").path, &status) == 0 {
      guard status.st_mode & S_IFMT == S_IFDIR else { return nil }
      contents = Directory(device: status.st_dev, inode: status.st_ino)
    } else {
      guard errno == ENOENT else { return nil }
      contents = nil
    }
  }

  /// False if the bundle or its Contents has been replaced since it was opened.
  public var isStillThere: Bool { OpenedBundle(url) == self }

  /// Moves only this bundle. A duplicate beside it was not opened, so nobody was
  /// asked about it. False if something changed, and then nothing has moved.
  ///
  /// The Finder knows none of our locks, so the checks that can change come last,
  /// after `belongs` has read the bundle's files.
  func move(
    belongs: () throws -> Bool, isCurrent: () -> Bool, trash: (URL) throws -> Void
  ) throws -> Bool {
    guard try belongs(), isCurrent(), isStillThere else { return false }
    try trash(url)
    return true
  }
}
