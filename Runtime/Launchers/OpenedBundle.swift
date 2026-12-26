import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// The bundle that a person opened. Another one can take its path later, so this
/// also remembers which folder on disk it was.
public struct OpenedBundle: Equatable, Sendable {
  public let url: URL
  private let device: dev_t
  private let inode: ino_t

  /// Nil if there is no folder at `url`. A link doesn't count.
  public init?(_ url: URL) {
    var status = stat()
    guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
    self.url = url
    device = status.st_dev
    inode = status.st_ino
  }

  /// False once it was moved away, even if a new bundle is in its place.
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
