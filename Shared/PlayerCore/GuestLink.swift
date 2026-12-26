import Foundation

/// Only the wire encoder and the eventual handoff need the whole address.
/// In particular, do not put a URL or a parser error in a diagnostic.
struct GuestLink: Sendable, CustomStringConvertible, CustomReflectable {
  static let byteLimit = 8192
  let address: String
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
    let end: String.Index
    if authority.first == "[" {
      guard let close = authority.firstIndex(of: "]") else { return nil }
      end = authority.index(after: close)
      let literal = String(authority[authority.index(after: authority.startIndex)..<close])
      var bytes = in6_addr()
      guard inet_pton(AF_INET6, literal, &bytes) == 1 else { return nil }
      host = String(authority[..<end])
    } else {
      end = authority.firstIndex(of: ":") ?? authority.endIndex
      guard let ascii = Self.asciiHost(String(authority[..<end])) else { return nil }
      host = ascii
    }
    let port = authority[end...]
    if !port.isEmpty {
      guard port.wholeMatch(of: /:[0-9]+/) != nil,
        let number = UInt16(port.dropFirst()), number > 0 else { return nil }
    }
    // Preserve signed path, query and fragment bytes. Never round-trip them through URLComponents.
    address = "\(lower)://\(host)\(port)\(tail)"
    guard address.utf8.count <= Self.byteLimit else { return nil }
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

  private static func asciiHost(_ input: String) -> String? {
    // IDNA versions disagree on these mappings. Never let the two systems choose different sites.
    let name = input.lowercased().precomposedStringWithCanonicalMapping
    guard !name.isEmpty, !name.contains("ß"), !name.contains("ς"),
      name.wholeMatch(of: /[\p{L}\p{M}\p{Nd}.\-]+/) != nil else { return nil }
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = name
    guard let ascii = parts.url?.host(), ascii.utf8.count <= 253,
      let decoded = parts.host, !decoded.contains("ß"), !decoded.contains("ς"),
      decoded.wholeMatch(of: /[\p{L}\p{M}\p{Nd}.\-]+/) != nil else { return nil }
    let labels = ascii.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.allSatisfy({ label in
      (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
        && label.wholeMatch(of: /[a-z0-9\-]+/) != nil
    }) else { return nil }
    // Browsers also recognise shortened, octal and hex forms of IPv4.
    if let last = labels.last, last.wholeMatch(of: /[0-9]+|0x[0-9a-f]*/) != nil {
      guard labels.count == 4, labels.allSatisfy({ UInt8($0).map { String($0) } == String($0) })
      else { return nil }
    }
    return ascii
  }
}
