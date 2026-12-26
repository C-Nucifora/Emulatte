import Foundation

/// Only these reasons leave the control stream. Guest diagnostics can contain app data.
public enum VirtualDeviceError: Error, Equatable, Sendable {
  case unsupported, busy, locked, displayAsleep, unavailable, refused
  case invalidReply, disconnected
  case notReady, duplicateWindow, staleWindow, notBound, invalidArgument
}

public enum VirtualIMEPolicy: String, Encodable, Sendable {
  case local, hide, fallback
}

public enum VirtualKeyAction: String, Sendable {
  case down, up
}

public enum VirtualTouchAction: String, Sendable {
  case down, move, up, cancel
}

public struct VirtualWindowGeometry: Equatable, Sendable {
  public let width: Int
  public let height: Int
  public let density: Int

  public init(width: Int, height: Int, density: Int) {
    self.width = width
    self.height = height
    self.density = density
  }

  /// The guest takes positive int32 values and computes the RGBA byte count in a long.
  var isValid: Bool {
    [width, height, density].allSatisfy { $0 > 0 && Int32(exactly: $0) != nil }
      && Int64(width) * Int64(height) <= Int64.max / 4
  }
}

struct VirtualDeviceRequest: Encodable, Sendable {
  let v = 1
  let op: String
  var request: Int64?
  var window: Int64?
  var generation: Int64?
  var package: String?
  var activity: String?
  var mode: String?
  var width: Int?
  var height: Int?
  var density: Int?
  var ime: VirtualIMEPolicy?
  var action: String?
  var keyCode: Int?
  var pointer: Int?
  var x: Int?
  var y: Int?
  var ticket: String?

  func frame() throws -> Data {
    let body = try JSONEncoder().encode(self)
    guard body.count <= 1 << 20 else { throw VirtualDeviceError.invalidArgument }
    var size = UInt32(body.count).bigEndian
    return withUnsafeBytes(of: &size) { Data($0) } + body
  }
}

enum VirtualDeviceReply: Decodable, Equatable, Sendable {
  struct Window: Decodable, Equatable, Sendable {
    let window: Int64
    let generation: Int64
    let display: Int32
  }

  case pending
  case ready(session: UUID, association: Int32, device: Int32)
  case success(request: Int64, window: Window?)
  case rejected(request: Int64)
  case top(Window, package: String, activity: String)
  case blocked(Window, package: String, activity: String, ticket: String?)
  case empty(Window)
  case stopped(Window)

  /// GuestSocket reads exactly the requested number of bytes, or throws on EOF.
  static func read(_ read: (Int) throws -> Data) throws -> Self {
    let prefix = try read(4)
    let size = prefix.reduce(0) { ($0 << 8) | Int($1) }
    guard prefix.count == 4, (1...16 << 20).contains(size) else {
      throw VirtualDeviceError.invalidReply
    }
    let body = try read(size)
    guard body.count == size else { throw VirtualDeviceError.invalidReply }
    return try decode(body)
  }

  static func decode(_ body: Data) throws -> Self {
    guard !body.contains(0), String(validating: body, as: UTF8.self) != nil,
      hasOnlyIntegerNumbers(body)
    else { throw VirtualDeviceError.invalidReply }
    do {
      return try CheckedJSON(body, bytes: 16 << 20).decode(Self.self)
    } catch let error as VirtualDeviceError {
      throw error
    } catch {
      throw VirtualDeviceError.invalidReply
    }
  }

  // JSONDecoder can round a decimal such as 9007199254740992.1 to an Int64.
  // V1 uses only integer tokens. Leave strings and JSON syntax to the decoder.
  private static func hasOnlyIntegerNumbers(_ body: Data) -> Bool {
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
      } else {
        if digit
          && (byte == UInt8(ascii: ".") || byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E"))
        {
          return false
        }
        digit = (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
      }
    }
    return true
  }

  private enum Key: CodingKey {
    case v, ok, error, code, request, event, session, association, device
    case window, generation, display, package, activity, ticket
  }

  init(from decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: Key.self)
    guard try fields.decode(Int.self, forKey: .v) == 1 else {
      throw VirtualDeviceError.invalidReply
    }
    let request = fields.contains(.request) ? try fields.decode(Int64.self, forKey: .request) : nil
    let event = fields.contains(.event) ? try fields.decode(String.self, forKey: .event) : nil
    let hasWindow =
      fields.contains(.window) || fields.contains(.generation) || fields.contains(.display)
    guard try fields.decode(Bool.self, forKey: .ok) else {
      guard event == nil, !hasWindow else { throw VirtualDeviceError.invalidReply }
      let error = try fields.decode(String.self, forKey: .error)
      let code = try fields.decodeIfPresent(String.self, forKey: .code)
      if code == "locked" || error == "locked" { throw VirtualDeviceError.locked }
      if let request {
        self = .rejected(request: request)
        return
      }
      switch error {
      case "unknown operation": throw VirtualDeviceError.unsupported
      case "VDM session already active": throw VirtualDeviceError.busy
      case "display asleep": throw VirtualDeviceError.displayAsleep
      case "unavailable": throw VirtualDeviceError.unavailable
      default: throw VirtualDeviceError.refused
      }
    }
    guard !fields.contains(.error), (request == nil) != (event == nil),
      event == "ready" || !fields.contains(.session)
    else { throw VirtualDeviceError.invalidReply }
    let window = hasWindow ? try Window(from: decoder) : nil
    if let window, window.generation <= 0 || window.display <= 0 {
      throw VirtualDeviceError.invalidReply
    }
    if let request {
      self = .success(request: request, window: window)
      return
    }
    switch (event, window) {
    case ("pending", nil):
      self = .pending
    case ("ready", nil):
      let association = try fields.decode(Int32.self, forKey: .association)
      let device = try fields.decode(Int32.self, forKey: .device)
      guard association > 0, device > 0 else { throw VirtualDeviceError.invalidReply }
      self = .ready(
        session: try fields.decode(UUID.self, forKey: .session),
        association: association, device: device)
    case ("top", let window?), ("blocked", let window?):
      let package = try fields.decode(String.self, forKey: .package)
      let activity = try fields.decode(String.self, forKey: .activity)
      guard !package.isEmpty, !activity.isEmpty else { throw VirtualDeviceError.invalidReply }
      if event == "top" {
        self = .top(window, package: package, activity: activity)
      } else {
        let ticket = try fields.decodeIfPresent(String.self, forKey: .ticket)
        guard ticket?.isEmpty != true else { throw VirtualDeviceError.invalidReply }
        self = .blocked(window, package: package, activity: activity, ticket: ticket)
      }
    case ("empty", let window?): self = .empty(window)
    case ("stopped", let window?): self = .stopped(window)
    default: throw VirtualDeviceError.invalidReply
    }
  }
}
