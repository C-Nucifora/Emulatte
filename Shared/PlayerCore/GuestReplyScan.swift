import Foundation

enum GuestReplyScan {
  // Reply decodes every optional collection, even on an unrelated operation.
  static let limits = [
    "features": 256,
    "displays": 64,
    "files": 16_384,
    "activities": 4_096, "permissions": 4_096, "apps": 16_384,
  ]

  static func check(_ data: Data) throws {
    _ = try JSONScan.read(data, arrays: limits, wordBytes: ["features": 256])
  }
}
