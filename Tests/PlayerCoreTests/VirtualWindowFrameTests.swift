import Foundation
import Testing

@testable import PlayerCore

@Suite("Virtual window CPU frames")
struct VirtualWindowFrameTests {
  private let id = VirtualWindowID(
    session: UUID(uuidString: "e65c1ce5-40eb-4562-8717-9967dff190b8")!,
    window: .min, generation: 9_007_199_254_740_993)
  private let ready =
    #"{"v":1,"ok":true,"event":"ready","window":-9223372036854775808,"generation":9007199254740993}"#
  private let header = """
    {"v":1,"ok":true,"event":"FRAME","window":-9223372036854775808,"generation":9007199254740993,
    "width":2,"height":2,"format":"RGBA8888","resource":0,"bytes":16,"sequence":9223372036854775807}
    """

  private func decode(_ message: String) throws -> VirtualFrameWire {
    try decode(body: Data(message.utf8))
  }

  private func decode(body: Data, extraBytes: Int = 0) throws -> VirtualFrameWire {
    let layout = try VirtualFrameLayout(id: id, width: 2, height: 2)
    var length = UInt32(body.count + extraBytes).bigEndian
    var reads = [withUnsafeBytes(of: &length) { Data($0) }, body].makeIterator()
    return try VirtualFrameWire.read(for: layout) { _ in
      let next = reads.next()
      return try #require(next)
    }
  }

  @Test(arguments: ["[", #"{"a":"#])
  func deepJSON(_ opening: String) throws {
    let data = Data(String(repeating: opening, count: 513).utf8)
    #expect(throws: VirtualWindowFrameError.invalidReply) { try decode(body: data) }
  }

  @Test func fullWidthIdentityAndReleaseTuple() throws {
    func fields(_ request: Data) throws -> NSDictionary {
      #expect(request.prefix(4).reduce(0) { ($0 << 8) | Int($1) } == request.count - 4)
      return try #require(JSONSerialization.jsonObject(with: request.dropFirst(4)) as? NSDictionary)
    }
    let attach = try fields(VirtualFrameWire.request(id))
    #expect(
      attach == [
        "v": 1, "op": "vdm.frames", "session": "e65c1ce5-40eb-4562-8717-9967dff190b8",
        "window": Int64.min, "generation": id.generation,
      ] as NSDictionary)
    #expect(try decode(ready) == .ready)
    #expect(try decode(header) == .frame(sequence: .max))
    let release = try fields(VirtualFrameWire.request(id, releasing: .max))
    #expect(
      release == [
        "v": 1, "op": "vdm.release", "window": Int64.min, "generation": id.generation,
        "sequence": Int64.max,
      ] as NSDictionary)
  }

  @Test func rejectsInvalidLayoutsBeforeAllocating() {
    let edge = Int(Int32.max)
    for (width, height, pitch) in [
      (0, 1, 4), (-1, 1, 4), (1, 0, 4), (1, -1, 4), (edge + 1, 1, (edge + 1) * 4),
      (1, edge + 1, 4), (edge, edge, edge * 4), (1, 1, -1), (2, 2, 7),
      (1, 2, Int.max), (1, 1, Int.max),
    ] {
      #expect(throws: VirtualWindowFrameError.invalidLayout) {
        try VirtualFrameLayout(id: id, width: width, height: height, bytesPerRow: pitch)
      }
    }
    let invalid = VirtualWindowID(session: id.session, window: 0, generation: 0)
    #expect(throws: VirtualWindowFrameError.invalidLayout) {
      try VirtualFrameLayout(id: invalid, width: 1, height: 1)
    }
  }

  @Test func keepsRowsTopDownAndMakesAllFourCornersOpaque() throws {
    let rgba = Data([1, 2, 3, 0, 4, 5, 6, 128, 7, 8, 9, 200, 10, 11, 12, 255])
    for pitch in [8, 11] {
      let layout = try VirtualFrameLayout(id: id, width: 2, height: 2, bytesPerRow: pitch)
      let frame = try layout.frame(sequence: 7, rgba: rgba)
      let pad = Data(count: pitch - 8)
      let top = Data([3, 2, 1, 255, 6, 5, 4, 255])
      let bottom = Data([9, 8, 7, 255, 12, 11, 10, 255])
      #expect(frame.id == id && frame.sequence == 7)
      #expect(frame.width == 2 && frame.height == 2 && frame.bytesPerRow == pitch)
      #expect(frame.bgra == top + pad + bottom + pad)
      #expect(throws: VirtualWindowFrameError.invalidReply) {
        try layout.frame(sequence: 8, rgba: rgba.dropLast())
      }
      #expect(throws: VirtualWindowFrameError.invalidReply) {
        try layout.frame(sequence: 8, rgba: rgba + Data([0]))
      }
    }
  }

  @Test func rejectsWrongIdentitiesAndMalformedFrames() {
    for (field, replacement) in [
      (#""v":1"#, #""v":2"#), ("true", "1"), ("FRAME", "ready"), ("FRAME", "frame"),
      (#""resource":0,"#, ""), (#""format":"RGBA8888","#, ""), (#""width":2,"#, ""),
      (#""bytes":16,"#, ""), (#""generation":9007199254740993,"#, ""),
      ("-9223372036854775808", "-9223372036854775809"), ("9007199254740993", "9007199254740992"),
      ("9007199254740993", "9007199254740993.0"), (#""window":"#, #""window":1,"window":"#),
      (#""width":2"#, #""width":1"#), (#""height":2"#, #""height":3"#),
      ("RGBA8888", "BGRA8888"), (#""resource":0"#, #""resource":12"#),
      (#""resource":0"#, #""resource":false"#), (#""bytes":16"#, #""bytes":1.6e1"#),
      (#""bytes":16"#, #""bytes":15"#), (#""bytes":16"#, #""bytes":9223372036854775807"#),
      ("9223372036854775807", "0"), ("9223372036854775807", "-1"),
      ("9223372036854775807", "9223372036854775808"), ("9223372036854775807", #""1""#),
    ] {
      #expect(
        throws: VirtualWindowFrameError.invalidReply, "Replacing \(field) with \(replacement)"
      ) {
        try decode(header.replacingOccurrences(of: field, with: replacement))
      }
    }
    for message in [
      "{}", "not JSON", ready.replacingOccurrences(of: "9007199254740993", with: "0"),
      ready.replacingOccurrences(of: "}", with: #","session":"other"}"#),
      ready.replacingOccurrences(of: "}", with: #","format":"RGBA8888"}"#),
      ready.replacingOccurrences(of: "}", with: ",}"),
    ] {
      #expect(throws: VirtualWindowFrameError.invalidReply, "\(message)") { try decode(message) }
    }
  }

  @Test func rejectsTruncatedAndNonUTF8Headers() throws {
    #expect(throws: VirtualWindowFrameError.invalidReply) {
      try decode(body: Data(header.utf8), extraBytes: 1)
    }
    #expect(throws: VirtualWindowFrameError.invalidReply) {
      try decode(body: try #require(ready.data(using: .utf16)))
    }
    #expect(throws: VirtualWindowFrameError.invalidReply) {
      try decode(body: Data(ready.utf8) + Data([0xff]))
    }
  }

  @Test func rejectsBadLengthsBeforeReadingAHeader() throws {
    let layout = try VirtualFrameLayout(id: id, width: 2, height: 2)
    for prefix in [
      Data([0, 0, 0]), Data([0, 0, 0, 0]), Data([1, 0, 0, 1]), Data(repeating: 255, count: 4),
    ] {
      var reads = 0
      #expect(throws: VirtualWindowFrameError.invalidReply) {
        try VirtualFrameWire.read(for: layout) { _ in
          reads += 1
          return prefix
        }
      }
      #expect(reads == 1)
    }
  }

  @Test func reportsGuestFailuresWithoutItsDiagnosticText() {
    #expect(throws: VirtualWindowFrameError.locked) {
      try decode(#"{"v":1,"ok":false,"error":"locked","code":"locked"}"#)
    }
    #expect(throws: VirtualWindowFrameError.refused) {
      try decode(#"{"v":1,"ok":false,"error":"busy","detail":"a: \"private\" reason 3.0"}"#)
    }
    #expect(throws: VirtualWindowFrameError.acquisitionFailed(-5)) {
      try decode(#"{"v":1,"ok":false,"error":"frame acquisition failed","code":-5}"#)
    }
  }
}
