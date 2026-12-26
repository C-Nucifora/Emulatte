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

  enum Removal: Equatable {
    case folder
    case items([String])
  }

  /// What goes to the Trash with this bundle. `owned` are the names in the folder
  /// that belong to the same launcher. A second bundle among them was not opened,
  /// so it stays, and so does everything it needs.
  func removal(owned: [String], all: [String]) -> Removal? {
    let name = url.lastPathComponent
    guard owned.contains(name) else { return nil }
    if all.contains(where: { $0 != name && $0.hasSuffix(".app") }) { return .items([name]) }
    return Set(owned) == Set(all) ? .folder : .items(owned)
  }
}
