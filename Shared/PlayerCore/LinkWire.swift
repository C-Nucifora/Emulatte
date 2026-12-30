import Foundation
import RecordIO

/// Reserved for the manager. Do not advertise this feature until the handlers exist.
enum LinkWire {
  // An Android image word. Constants named "feature" are read as engine words
  // by the engine contract test.
  static let imageWord = "links"
  static let allowAppSchemes = false

  enum Failure: Error { case invalid, declined }

  struct Target: Codable, Sendable {
    let package: String
    let activity: String
    let versionCode: Int64

    var valid: Bool {
      versionCode >= 0 && package.utf8.count <= 223
        && package.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+/) != nil
        && activity.wholeMatch(of: /[a-zA-Z_$][a-zA-Z0-9_$.]*/) != nil
    }
  }

  enum Request: Sendable, CustomStringConvertible, CustomReflectable {
    case watch
    case resolve(GuestLink)
    case open(GuestLink, Target, display: Int32)

    // Request traces carry just the operation, never the wire payload.
    var description: String {
      switch self {
      case .watch: "links.watch"
      case .resolve: "links.resolve"
      case .open: "links.open"
      }
    }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    func payload() throws -> Data {
      struct Body: Encodable {
        let v = 1
        let op: String
        var url: String?
        var target: Target?
        var display: Int32?
      }
      var body = Body(op: description)
      switch self {
      case .watch: break
      case .resolve(let link):
        guard link.isWeb || allowAppSchemes else { throw Failure.invalid }
        body.url = link.address
      case .open(let link, let target, let display):
        guard link.isWeb || allowAppSchemes, target.valid, display > 0 else { throw Failure.invalid }
        body.url = link.address
        body.target = target
        body.display = display
      }
      guard let bytes = try? JSONEncoder().encode(body) else { throw Failure.invalid }
      return bytes
    }

    func reply(_ data: Data) throws -> Reply {
      struct Body: Decodable {
        let v: Int
        let ok: Bool
        let event: String?
        let seq: Int64?
        let display: Int32?
        let url: String?
        let targets: [Target]?
      }
      guard let body = try? CheckedJSON(data, bytes: 16 << 20).decode(Body.self), body.v == 1
      else { throw Failure.invalid }
      // Never propagate a decoder error or a guest-supplied error message.
      guard body.ok else { throw Failure.declined }
      switch (self, body.event) {
      case (.watch, "ready"): return .ready
      case (.watch, "disconnected"): return .disconnected
      case (.watch, "offer"):
        guard let seq = body.seq, seq > 0, let display = body.display, display > 0,
          let url = body.url, let link = GuestLink(url) else { throw Failure.invalid }
        return .offer(seq: seq, display: display, link: link)
      case (.resolve, nil):
        guard let targets = body.targets, targets.allSatisfy(\.valid) else { throw Failure.invalid }
        return .targets(targets)
      case (.open, nil) where body.targets == nil: return .opened
      default: throw Failure.invalid
      }
    }
  }

  enum Reply: Sendable, CustomStringConvertible, CustomReflectable {
    case ready, disconnected, opened
    case offer(seq: Int64, display: Int32, link: GuestLink)
    case targets([Target])

    var description: String {
      switch self {
      case .ready: "ready"
      case .disconnected: "disconnected"
      case .opened: "opened"
      case .offer: "offer"
      case .targets: "targets"
      }
    }
    var customMirror: Mirror { Mirror(self, children: [:]) }
  }
}
