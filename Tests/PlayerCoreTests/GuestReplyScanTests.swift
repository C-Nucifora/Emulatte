import Foundation
import Testing

@testable import PlayerCore

struct GuestReplyScanTests {
  @Test(arguments: [
    ("features", 256),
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

  @Test(arguments: ["é", #"\u00e9"#, #"\ud83d\ude00"#, "🎮", #"\\"#, #"\""#])
  func imageWordsCountDecodedBytes(_ character: String) throws {
    let width = character == "🎮" || character.hasPrefix(#"\ud"#) ? 4
      : character == "é" || character.hasPrefix(#"\u"#) ? 2 : 1
    let word = String(repeating: character, count: 256 / width)
    func image(_ text: String) -> Data {
      Data(#"{"image":{"featur\u0065s":["vdm","\#(text)"]}}"#.utf8)
    }
    try GuestReplyScan.check(image(word))
    #expect(throws: JSONScan.Failure.tooLarge) { try GuestReplyScan.check(image(word + "x")) }
  }

  @Test func escapedAndDuplicateKeys() {
    let items = String(repeating: "0,", count: 16_384) + "0"
    let data = Data(#"{"apps":[],"\u0061pps":[\#(items)]}"#.utf8)
    #expect(throws: JSONScan.Failure.tooLarge) { try GuestReplyScan.check(data) }
  }
}
