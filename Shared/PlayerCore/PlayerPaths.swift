#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation

public enum PlayerPaths {
  public static let identifier = "org.local.emulatte"
  public static let support = PlayerData.current.support
  public static let launchers = PlayerData.current.launchers
  public static let session = PlayerData.Support.session.inFolder(support)

  public static func privateDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var status = stat()
    guard lstat(directory.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
      status.st_uid == getuid(), status.st_mode & 0o077 == 0
    else {
      throw PlayerError("Use a private folder owned by this Mac account. Check \(directory.path) in Finder.")
    }
  }
}
