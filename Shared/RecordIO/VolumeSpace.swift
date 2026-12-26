import Foundation

/// Reads how much space a volume says is free. That number is only good for a limit or an early
/// refusal. It reserves nothing, other programs write too, and it can ignore a quota. APFS also
/// refuses writes while it still reports a few megabytes. So whoever writes has to handle a full
/// disk as well. `FullDisk` recognises it.
package enum VolumeSpace {
  /// Takes the largest of `readings`, or asks `statfs` if there is none. Accepting its figure can
  /// let work start that then runs out of space, which the write reports. Refusing instead would
  /// block a disk that has plenty. Nil if nothing sensible is known.
  package static func bytes(
    _ readings: [Int64?], at folder: URL, fallback: (URL) -> UInt64? = statfsBytes
  ) -> UInt64? {
    readings.compactMap { $0.flatMap(UInt64.init(exactly:)) }.max() ?? fallback(folder)
  }

  package static func statfsBytes(at folder: URL) -> UInt64? {
    #if canImport(Darwin)
      var info = statfs()
      guard statfs(folder.path, &info) == 0 else { return nil }
      return bytes(
        available: UInt64(info.f_bavail), total: UInt64(info.f_blocks), block: UInt64(info.f_bsize))
    #else
      var info = statvfs()
      guard statvfs(folder.path, &info) == 0 else { return nil }
      return bytes(
        available: UInt64(info.f_bavail), total: UInt64(info.f_blocks), block: UInt64(info.f_frsize))
    #endif
  }

  /// Nil for figures that can't be true. The first two count blocks. A volume whose size in bytes
  /// overflows, or a share that reports no total, is unknown too. If no other reading works, a
  /// file from Android without a size, a compressed package and the image install are refused.
  /// A file with a size is still accepted up to that size.
  package static func bytes(available: UInt64, total: UInt64, block: UInt64) -> UInt64? {
    guard block > 0, total > 0, available <= total,
      !total.multipliedReportingOverflow(by: block).overflow
    else { return nil }
    return available * block
  }
}
