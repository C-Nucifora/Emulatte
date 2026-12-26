import Foundation

/// The frame connection carries one ready reply and then alternating FRAME and release messages.
enum VirtualFrameWire: Equatable {
  case ready
  case frame(sequence: Int64)

  private struct Request: Encodable {
    let v = 1
    let op: String
    let window: Int64
    let generation: Int64
    let session: String?
    let sequence: Int64?
  }

  static func request(_ id: VirtualWindowID, releasing sequence: Int64? = nil) throws -> Data {
    // VdmSession compares UUID strings exactly. FrameLease expects only the release tuple.
    let request = Request(
      op: sequence == nil ? "vdm.frames" : "vdm.release", window: id.window,
      generation: id.generation,
      session: sequence == nil ? id.session.uuidString.lowercased() : nil,
      sequence: sequence)
    let body = try JSONEncoder().encode(request)
    var size = UInt32(body.count).bigEndian
    return withUnsafeBytes(of: &size) { Data($0) } + body
  }

  static func read(for layout: VirtualFrameLayout, from read: (Int) throws -> Data) throws -> Self {
    let prefix = try read(4)
    let size = prefix.reduce(0) { ($0 << 8) | Int($1) }
    // Same JSON reply bound as GuestClient. Pixels follow separately, without another prefix.
    guard prefix.count == 4, (1...16 << 20).contains(size) else {
      throw VirtualWindowFrameError.invalidReply
    }
    let body = try read(size)
    guard body.count == size, let count = fieldCount(body),
      let fields = try? CheckedJSON(body, bytes: 16 << 20).decode([String: Field].self),
      fields.count == count, fields["v"] == .number(1), case .flag(let ok) = fields["ok"]
    else { throw VirtualWindowFrameError.invalidReply }
    if let session = fields["session"], session != .text(layout.id.session.uuidString.lowercased())
    {
      throw VirtualWindowFrameError.invalidReply
    }
    if let window = fields["window"], window != .number(layout.id.window) {
      throw VirtualWindowFrameError.invalidReply
    }
    if let generation = fields["generation"], generation != .number(layout.id.generation) {
      throw VirtualWindowFrameError.invalidReply
    }
    if !ok {
      guard case .text = fields["error"] else { throw VirtualWindowFrameError.invalidReply }
      if fields["code"] == .text("locked") { throw VirtualWindowFrameError.locked }
      if case .number(let code) = fields["code"], code < 0 {
        throw VirtualWindowFrameError.acquisitionFailed(code)
      }
      // Never forward the guest's error or debug detail.
      throw VirtualWindowFrameError.refused
    }
    guard fields["error"] == nil, fields["code"] == nil,
      fields["window"] != nil, fields["generation"] != nil
    else { throw VirtualWindowFrameError.invalidReply }
    if fields["event"] == .text("ready") {
      guard fields["sequence"] == nil, fields["resource"] == nil, fields["bytes"] == nil,
        fields["width"] == nil, fields["height"] == nil, fields["format"] == nil
      else { throw VirtualWindowFrameError.invalidReply }
      return .ready
    }
    guard fields["event"] == .text("FRAME"), fields["resource"] == .number(0),
      fields["format"] == .text("RGBA8888"),
      fields["width"] == .number(Int64(layout.width)),
      fields["height"] == .number(Int64(layout.height)),
      fields["bytes"] == .number(Int64(layout.payloadBytes)),
      case .number(let sequence) = fields["sequence"], sequence > 0
    else { throw VirtualWindowFrameError.invalidReply }
    return .frame(sequence: sequence)
  }

  private enum Field: Equatable, Decodable {
    case number(Int64)
    case flag(Bool)
    case text(String)

    init(from decoder: any Decoder) throws {
      let value = try decoder.singleValueContainer()
      if let number = try? value.decode(Int64.self) {
        self = .number(number)
      } else if let flag = try? value.decode(Bool.self) {
        self = .flag(flag)
      } else {
        self = .text(try value.decode(String.self))
      }
    }
  }

  /// JSONDecoder accepts 1.0 and 1e0 as integers and collapses duplicate keys. V1 replies are
  /// flat, so each comma outside strings must introduce another distinct field.
  private static func fieldCount(_ body: Data) -> Int? {
    guard !body.contains(0), String(validating: body, as: UTF8.self) != nil else { return nil }
    var count = 1
    var quoted = false
    var escaped = false
    var digit = false
    for byte in body {
      if escaped {
        escaped = false
      } else if byte == UInt8(ascii: "\"") {
        quoted.toggle()
      } else if quoted {
        escaped = byte == UInt8(ascii: "\\")
      } else if byte == UInt8(ascii: ",") {
        count += 1
      } else if digit
        && (byte == UInt8(ascii: ".") || byte == UInt8(ascii: "e")
          || byte == UInt8(ascii: "E"))
      {
        return nil
      }
      digit = !quoted && (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
    return count
  }
}
