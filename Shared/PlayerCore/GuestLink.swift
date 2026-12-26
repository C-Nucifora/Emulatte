import Foundation

/// Only the wire encoder and the eventual handoff need the whole address.
/// In particular, do not put a URL or a parser error in a diagnostic.
struct GuestLink: Sendable, CustomStringConvertible, CustomReflectable {
  static let byteLimit = 8192
  let address: String
  /// Show the scheme alongside this ASCII host and any nondefault port for review.
  let host: String
  let isWeb: Bool
  var description: String { "<link>" }
  var customMirror: Mirror { Mirror(self, children: [:]) }

  private static let blocked: Set<String> = [
    "file", "content", "android.resource", "resource", "local", "filesystem", "jar", "about",
    "data", "javascript", "intent", "blob", "tel", "sms", "smsto", "mms", "mmsto", "mailto",
  ]

  init?(_ input: String, allowApps: Bool = false) {
    guard input.utf8.count <= Self.byteLimit,
      input.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
      !input.utf8.contains(92), let separator = input.range(of: "://")
    else { return nil }
    let scheme = input[..<separator.lowerBound]
    guard scheme.wholeMatch(of: /[A-Za-z][A-Za-z0-9+.\-]*/) != nil else { return nil }
    let lower = scheme.lowercased()
    isWeb = lower == "http" || lower == "https"
    guard isWeb || (allowApps && !Self.blocked.contains(lower)) else { return nil }

    let rest = input[separator.upperBound...]
    let authority = rest.prefix { !"/?#".contains($0) }
    let tail = rest.dropFirst(authority.count)
    guard Self.validEscapes(tail), !authority.contains("@"), !authority.contains("%") else { return nil }
    let name: String
    let end: String.Index
    if authority.first == "[" {
      guard let close = authority.firstIndex(of: "]") else { return nil }
      end = authority.index(after: close)
      let literal = String(authority[authority.index(after: authority.startIndex)..<close])
      // Some system parsers accept leading zeros in embedded IPv4 octets.
      if literal.contains("."), let tail = literal.split(separator: ":").last,
        tail.split(separator: ".").contains(where: { $0.count > 1 && $0.first == "0" })
      { return nil }
      var bytes = in6_addr()
      guard inet_pton(AF_INET6, literal, &bytes) == 1 else { return nil }
      let octets = withUnsafeBytes(of: bytes) { Array($0) }
      guard !Self.localIPv6(octets) else { return nil }
      name = String(authority[..<end])
    } else {
      end = authority.firstIndex(of: ":") ?? authority.endIndex
      guard let ascii = Self.asciiHost(String(authority[..<end])) else { return nil }
      name = ascii
    }
    let port = authority[end...]
    if port.isEmpty {
      host = name
    } else {
      guard port.wholeMatch(of: /:[0-9]+/) != nil,
        let number = UInt16(port.dropFirst()), number > 0 else { return nil }
      let standard = (lower == "https" && number == 443) || (lower == "http" && number == 80)
      host = standard ? name : "\(name):\(number)"
    }
    // Preserve signed path, query and fragment bytes. Never round-trip them through URLComponents.
    address = "\(lower)://\(name)\(port)\(tail)"
    guard address.utf8.count <= Self.byteLimit else { return nil }
  }

  private static func localIPv6(_ bytes: [UInt8]) -> Bool {
    if bytes.prefix(15).allSatisfy({ $0 == 0 }) { return bytes[15] <= 1 }
    // Check both IPv4-compatible (::/96) and IPv4-mapped (::ffff:0:0/96) literals.
    guard bytes.prefix(10).allSatisfy({ $0 == 0 }) else { return false }
    let compatible = bytes[10] == 0 && bytes[11] == 0
    let mapped = bytes[10] == 255 && bytes[11] == 255
    return (compatible || mapped)
      && (bytes[12] == 127 || bytes.suffix(4).allSatisfy { $0 == 0 })
  }

  private static func validEscapes(_ tail: Substring) -> Bool {
    var bytes = tail.utf8.makeIterator()
    while let byte = bytes.next() {
      if byte == 37 {  // Percent escape
        guard let a = bytes.next(), let b = bytes.next(),
          let value = UInt8(String(decoding: [a, b], as: UTF8.self), radix: 16),
          value >= 32, value != 127, value != 92 else { return false }
      }
    }
    return true
  }

  // A name outside this set can still resolve to loopback. Validation never queries DNS.
  private static let localNames: Set<String> = [
    "localhost", "ip6-localhost", "ip6-loopback", "localhost4", "localhost6",
    "localhost.localdomain", "localhost6.localdomain6",
  ]

  private static let ambiguous = CharacterSet(charactersIn: "ßς\u{115f}\u{1160}\u{17b4}\u{17b5}\u{3164}\u{ffa0}")

  private static func asciiHost(_ input: String) -> String? {
    // Either side may refuse a Unicode name. Reject known conflicting IDNA mappings.
    let name = input.lowercased().precomposedStringWithCanonicalMapping
    guard !name.isEmpty, name.rangeOfCharacter(from: ambiguous) == nil,
      name.wholeMatch(of: /[\p{L}\p{M}\p{Nd}.\-]+/) != nil else { return nil }
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = name
    guard let ascii = parts.url?.host(), ascii.utf8.count <= 253,
      let decoded = parts.host, decoded.rangeOfCharacter(from: ambiguous) == nil,
      decoded.wholeMatch(of: /[\p{L}\p{M}\p{Nd}.\-]+/) != nil else { return nil }
    guard !localNames.contains(ascii), !ascii.hasSuffix(".localhost") else { return nil }
    let labels = ascii.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.allSatisfy({ label in
      (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
        && label.wholeMatch(of: /[a-z0-9\-]+/) != nil
    }) else { return nil }
    // Browsers also recognise shortened, octal and hex forms of IPv4.
    if let last = labels.last, last.wholeMatch(of: /[0-9]+|0x[0-9a-f]*/) != nil {
      guard labels.count == 4, labels.first != "127", ascii != "0.0.0.0",
        labels.allSatisfy({ UInt8($0).map { String($0) } == String($0) })
      else { return nil }
    }
    return ascii
  }
}
