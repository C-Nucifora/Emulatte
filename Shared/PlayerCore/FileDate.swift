import Foundation

/// A file's time as the guest takes it, in milliseconds since 1970.
enum FileDate {
  /// Nil without a usable time. Volumes and archives that have none report the start
  /// of 1970. Android can't do anything with a time in the future, and the guest
  /// refuses anything older than 1970.
  static func milliseconds(seconds: Int, nanoseconds: Int, now: Date = .now) -> Int64? {
    // Compared in seconds first, because a damaged time can be too large for the rest.
    guard seconds > 0, Double(seconds) <= now.timeIntervalSince1970 else { return nil }
    let time = Int64(seconds) * 1000 + Int64(nanoseconds / 1_000_000)
    return time <= Int64(now.timeIntervalSince1970 * 1000) ? time : nil
  }
}
