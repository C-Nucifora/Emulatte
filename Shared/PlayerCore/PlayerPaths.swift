#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation

public enum PlayerPaths {
  public static let identifier = "org.local.emulatte"
  #if canImport(Darwin)
    public static let support = URL.applicationSupportDirectory.appending(
      path: "Emulatte", directoryHint: .isDirectory)
  #else
    // Only tests run here, and they pass folders of their own.
    public static let support = FileManager.default.temporaryDirectory.appending(
      path: "Emulatte", directoryHint: .isDirectory)
  #endif
  public static let launchers = FileManager.default.homeDirectoryForCurrentUser
    .appending(path: "Applications/Emulatte", directoryHint: .isDirectory)
  public static let session = support.appending(path: "Session.json")

  public static func privateDirectory(_ directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var status = stat()
    guard lstat(directory.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
      status.st_uid == getuid(), status.st_mode & 0o077 == 0
    else {
      throw PlayerError("Use a private folder owned by this Mac account. Check \(directory.path).")
    }
  }
}
