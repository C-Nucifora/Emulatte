/// Counts since engine start. Network counts are the flows open now.
public struct EngineStats: Encodable, Sendable {
  /// The word in the engine's answer to `features` that says it takes `stats`.
  public static let feature = "stats"

  public struct Display: Encodable, Sendable {
    public private(set) var published: UInt64 = 0
    public private(set) var read: UInt64 = 0
    public private(set) var skipped: UInt64 = 0
    public private(set) var unchanged: UInt64 = 0

    fileprivate mutating func set(_ field: Substring, to value: UInt64) {
      switch field {
      case "published": published = value
      case "read": read = value
      case "skipped": skipped = value
      case "unchanged": unchanged = value
      default: break
      }
    }
  }

  public private(set) var exits: [Int: [String: UInt64]] = [:]
  public private(set) var mmio: [String: UInt64] = [:]
  public private(set) var displays: [Int: Display] = [:]
  public let flushes: UInt64
  public let flushMicroseconds: UInt64
  public let syncs: UInt64
  public let tcp: UInt64
  public let udp: UInt64

  // A missing counter means this engine doesn't report it.
  public let punchUnsupported: UInt64?
  private let punchMicroseconds: UInt64?
  private let maxPunchMicroseconds: UInt64?
  private let punchedBytes: UInt64?
  private let punchErrors: UInt64?

  private enum CodingKeys: String, CodingKey {
    case exits, mmio, displays, flushes, flushMicroseconds, syncs, tcp, udp
    case punchedBytes = "disk.punched_bytes"
    case punchErrors = "disk.punch_errors"
    case punchUnsupported = "disk.punch_unsupported"
    case punchMicroseconds = "disk.punch_us"
    case maxPunchMicroseconds = "disk.punch_max_us"
  }

  package init(body: String) throws(EngineError) {
    let invalid = EngineError.protocolViolation(line: "ok \(body)")
    var counters: [Substring: UInt64] = [:]
    for word in body.split(whereSeparator: \.isWhitespace) {
      let pair = word.split(separator: "=", omittingEmptySubsequences: false)
      guard pair.count == 2, !pair[0].isEmpty, let count = UInt64(pair[1]),
        counters.updateValue(count, forKey: pair[0]) == nil
      else { throw invalid }
    }
    guard let flushes = counters["disk.flushes"], let time = counters["disk.flush_us"],
      let syncs = counters["disk.syncs"], let tcp = counters["net.tcp"], let udp = counters["net.udp"]
    else { throw invalid }
    self.flushes = flushes
    flushMicroseconds = time
    self.syncs = syncs
    self.tcp = tcp
    self.udp = udp
    punchedBytes = counters["disk.punched_bytes"]
    punchErrors = counters["disk.punch_errors"]
    punchUnsupported = counters["disk.punch_unsupported"]
    punchMicroseconds = counters["disk.punch_us"]
    maxPunchMicroseconds = counters["disk.punch_max_us"]
    for (key, count) in counters {
      if let field = key.wholeMatch(of: /cpu([0-9]+)\.([a-z0-9_]+)/) {
        guard let index = Int(field.1) else { throw invalid }
        exits[index, default: [:]][String(field.2)] = count
      } else if let field = key.wholeMatch(of: /display([0-9]+)\.([a-z0-9_]+)/) {
        guard let index = Int(field.1), EngineCommand.displays.contains(index) else { throw invalid }
        displays[index, default: Display()].set(field.2, to: count)
      } else if let field = key.wholeMatch(of: /mmio\.([a-z0-9_]+(?:\.[a-z0-9_]+)?)/) {
        mmio[String(field.1)] = count
      }
    }
  }
}
