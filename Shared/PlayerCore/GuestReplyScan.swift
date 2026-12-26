import Foundation

enum GuestReplyScan {
  // Reply decodes every optional collection, even on an unrelated operation.
  static let limits = [
    "features": 256,
    "displays": 64,
    "files": 16_384,
    "activities": 4_096, "permissions": 4_096, "apps": 16_384,
  ]

  // Each record and each field is one value. Include room for the envelope.
  static func budget(_ operation: String) -> Int {
    switch operation {
    case "list": 16_384 * 8 + 16
    case "obb.list": 16_384 * 3 + 16
    case "app.info": 4_096 * 6 + 32
    case "displays": 64 * 8 + 16
    default: 256 + 16
    }
  }

  @discardableResult
  static func check(_ data: Data, operation: String = "list") throws -> CheckedJSON {
    try CheckedJSON(data, bytes: 16 << 20, values: budget(operation), arrays: limits,
                    wordBytes: ["features": 256], maxArray: 16_384)
  }
}
