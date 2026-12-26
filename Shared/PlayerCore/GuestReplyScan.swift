import Foundation

enum GuestReplyScan {
  // Reply decodes every optional collection, even on an unrelated operation.
  static let limits = ["apps": 16_384]

  static func check(_ data: Data) throws {
    _ = try JSONScan.read(data, arrays: limits)
  }
}
