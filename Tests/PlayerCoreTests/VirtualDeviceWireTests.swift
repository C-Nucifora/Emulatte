import Foundation
import Testing

@testable import PlayerCore

@Suite("Virtual device control wire")
struct VirtualDeviceWireTests {
  private func decode(_ json: String) throws -> VirtualDeviceReply {
    try VirtualDeviceReply.decode(Data(json.utf8))
  }

  @Test func writesBigEndianByteCountsAndSignedIntegers() throws {
    let frame = try VirtualDeviceRequest(
      op: "vdm.launch", request: .max, window: .min, generation: 9_007_199_254_740_993,
      activity: "org.example.絵"
    ).frame()
    let size = frame.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    #expect(size == frame.count - 4)
    let json = String(decoding: frame.dropFirst(4), as: UTF8.self)
    #expect(json.contains(#""request":9223372036854775807"#))
    #expect(json.contains(#""window":-9223372036854775808"#))
    #expect(json.contains(#""generation":9007199254740993"#))
    #expect(json.contains("org.example.絵"))
    #expect(throws: VirtualDeviceError.invalidArgument) {
      try VirtualDeviceRequest(op: "vdm.launch", activity: String(repeating: "\n", count: 1 << 19))
        .frame()
    }
  }

  @Test func readsAnExactFrameWithNoLostBits() throws {
    let json =
      #"{"v":1,"ok":true,"request":-9223372036854775808,"window":9007199254740993,"#
      + #""generation":9223372036854775807,"display":19}"#
    let body = Data(json.utf8)
    var sizes: [Int] = []
    let reply = try VirtualDeviceReply.read { count in
      sizes.append(count)
      return count == 4 ? Data([0, 0, 0, UInt8(body.count)]) : body
    }
    #expect(sizes == [4, body.count])
    #expect(
      reply
        == .success(
          request: .min,
          window: .init(window: 9_007_199_254_740_993, generation: .max, display: 19)))
    #expect(
      try decode(#"{"v":1,"ok":true,"request":9223372036854775807}"#)
        == .success(request: .max, window: nil))
  }

  @Test func rejectsBadLengthsBeforeReadingTheBody() {
    for prefix: [UInt8] in [[0, 0, 1], [0, 0, 0, 0], [1, 0, 0, 1], [255, 255, 255, 255]] {
      var reads = 0
      #expect(throws: VirtualDeviceError.invalidReply) {
        try VirtualDeviceReply.read { _ in
          reads += 1
          return Data(prefix)
        }
      }
      #expect(reads == 1)
    }
    #expect(throws: VirtualDeviceError.invalidReply) {
      try VirtualDeviceReply.read { _ in Data([0, 0, 0, 127]) }
    }
  }

  @Test func malformedAndAmbiguousMessagesFailClosed() {
    for json in [
      #"{"v":2,"ok":true,"event":"pending"}"#,
      #"{"v":1,"ok":1,"event":"pending"}"#,
      #"{"v":1,"ok":true,"event":"unknown"}"#,
      #"{"v":1,"ok":true,"event":"pending","request":1}"#,
      #"{"v":1,"ok":true,"event":"ready","session":"invalid","device":1,"association":1}"#,
      #"{"v":1,"ok":true,"event":"ready","session":"e65c1ce5-40eb-4562-8717-9967dff190b8"}"#,
      #"{"v":1,"ok":true,"event":"stopped","window":0,"generation":0,"display":1}"#,
      #"{"v":1,"ok":true,"event":"empty","window":1,"generation":1,"display":0}"#,
      #"{"v":1,"ok":true,"event":"top","window":1,"generation":1,"display":1}"#,
      #"{"v":1,"ok":true,"request":1,"window":0,"generation":1}"#,
      #"{"v":1,"ok":true,"request":1,"error":"bad"}"#,
      #"{"v":1,"ok":true,"request":null}"#,
      #"{"v":1,"ok":false,"event":"ready","error":"bad"}"#,
      #"{"v":1,"ok":true}"#,
      #"{"v":1,"ok":true,"request":1}{}"#,
    ] {
      #expect(throws: VirtualDeviceError.invalidReply) { try decode(json) }
    }
    for token in [
      "true", #""9""#, "1e2", "1.0", "9007199254740992.1", "9223372036854775808",
      "-9223372036854775809",
    ] {
      let json = #"{"v":1,"ok":true,"request":1,"window":\#(token),"generation":1,"display":2}"#
      #expect(throws: VirtualDeviceError.invalidReply) { try decode(json) }
    }
    let pending = #"{"v":1,"ok":true,"event":"pending"}"#
    for data in [
      Data(pending.utf8) + [0], Data(pending.utf8) + [0xff],
      Data(pending.utf16.flatMap { [UInt8($0), 0] }),
    ] {
      #expect(throws: VirtualDeviceError.invalidReply) { try VirtualDeviceReply.decode(data) }
    }
  }

  @Test func exposesOnlyKnownFailureReasons() throws {
    for (reason, expected): (String, VirtualDeviceError) in [
      ("locked", .locked), ("display asleep", .displayAsleep), ("unavailable", .unavailable),
      ("VDM session already active", .busy), ("unknown operation", .unsupported),
      ("private app data", .refused),
    ] {
      let json = #"{"v":1,"ok":false,"error":"\#(reason)","detail":"private 1.2e3"}"#
      #expect(throws: expected) { try decode(json) }
    }
    #expect(throws: VirtualDeviceError.locked) {
      try decode(#"{"v":1,"ok":false,"error":"private","code":"locked"}"#)
    }
    let json = #"{"v":1,"ok":false,"request":7,"error":"secret","detail":"private \"1.4\""}"#
    #expect(try decode(json) == .rejected(request: 7))
  }
}
