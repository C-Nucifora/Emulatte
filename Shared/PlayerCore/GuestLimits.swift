import Darwin

/// What the guest can make this Mac hold, store or show. The guest service has matching limits
/// in GuestLimits.java, so these normally only matter if it misbehaves.
enum GuestLimits {
  // MARK: Replies

  /// Ordinary requests only. Prompts, transfers and streams can stay open longer.
  static let reply = Duration.seconds(60)

  // MARK: Shared folder

  /// Files the Mac holds open for Android at once. This is half of what the process may open, so
  /// a share that uses all of it still leaves as many for windows, engine connections and the
  /// app's own files. The app raises its limit when it starts (`OpenFileLimit`). The guest service
  /// stops much earlier by itself, because Android keeps a buffer for each open file.
  static var folderHandles: Int {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 128 }
    return OpenFileLimit.shareAllowance(soft: limit.rlim_cur)
  }
  /// Files and folders that have an ID in one share. Each takes about 1.3 KB, so this is about
  /// 315 MiB. macOS itself tracks a similar number of files at once.
  static let folderNodes = 250_000

  // MARK: Received files

  /// Disk space that a file from Android leaves free, if the disk has that much.
  static let reservedDiskBytes: Int64 = 2 << 30
  /// If the free space is unknown, the size that Android gives is the limit. Without one, the
  /// file is refused.
  static func receivedBytes(free: Int64) -> Int64 { max(free / 2, free - reservedDiskBytes) }

  // MARK: Notifications

  /// UTF-16 units. macOS shows about 60 characters of a label or title.
  static let alertLabel = 128
  static let alertTitle = 256
  /// Android cuts notification text at the same length.
  static let alertText = 1024
  /// Android allows an app the same number of notifications.
  static let alertsPerApp = 50
  /// Ten apps at that limit.
  static let alerts = 500
  /// An app can show this many alerts or updates at once. After that they wait.
  static let alertBurst = 20
  static let alertsPerSecond = 1.0
}
