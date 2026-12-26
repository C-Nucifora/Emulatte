import Foundation
import Testing

@testable import PlayerCore

@Suite("File dates for Android")
struct FileDateTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000.5)

  @Test(arguments: [
    (1_609_556_645, 0, 1_609_556_645_000), (1_609_556_645, 999_999_999, 1_609_556_645_999),
    // The first second that counts, and the present.
    (1, 0, 1000), (1_800_000_000, 500_000_000, 1_800_000_000_500),
  ])
  func aTimeInThePastIsSent(seconds: Int, nanoseconds: Int, expected: Int64) {
    #expect(
      FileDate.milliseconds(seconds: seconds, nanoseconds: nanoseconds, now: now) == expected)
  }

  @Test(arguments: [
    // Right after now, and far enough to overflow.
    (1_800_000_000, 501_000_000), (1_800_000_001, 0), (Int.max, 999_999_999),
    // Before 1970, and a volume that has no dates.
    (-1, 999_999_999), (-86_400, 0), (Int.min, 0), (0, 0), (0, 5_000_000),
  ])
  func anyOtherTimeIsNot(seconds: Int, nanoseconds: Int) {
    #expect(FileDate.milliseconds(seconds: seconds, nanoseconds: nanoseconds, now: now) == nil)
  }
}
