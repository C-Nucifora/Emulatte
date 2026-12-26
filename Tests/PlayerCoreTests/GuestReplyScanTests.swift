import Foundation
import Testing

@testable import PlayerCore

struct GuestReplyScanTests {
  @Test(arguments: [
    ("displays", 64),
    ("files", 16_384),
    ("activities", 4_096), ("permissions", 4_096), ("apps", 16_384),
  ])
  func lists(_ key: String, _ limit: Int) throws {
    func reply(_ count: Int) -> Data {
      let items = String(repeating: "{},", count: count - 1) + "{}"
      return Data(#"{"v":1,"ok":true,"\#(key)":[\#(items)]}"#.utf8)
    }
    try GuestReplyScan.check(reply(limit))
    #expect(throws: JSONScan.Failure.tooLarge) { try GuestReplyScan.check(reply(limit + 1)) }
  }

  @Test func escapedAndDuplicateKeys() {
    let items = String(repeating: "0,", count: 16_384) + "0"
    let data = Data(#"{"apps":[],"\u0061pps":[\#(items)]}"#.utf8)
    #expect(throws: JSONScan.Failure.tooLarge) { try GuestReplyScan.check(data) }
  }
}
