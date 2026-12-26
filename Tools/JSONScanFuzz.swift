import Foundation

// Seeded differential test of JSONScan against JSONDecoder. Run it with Tools/fuzz-json-scan.sh.
//
// The property that matters: when the scan accepts a document under some array limits, the tree
// that JSONDecoder builds from the same bytes has no more values, no more depth and no longer
// limited array than the scan allowed. Accepted documents are decoded through CheckedJSON, as
// the app decodes them, so a trap there ends the run and is a finding.

private struct Random {
  var state: UInt64
  init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
  mutating func below(_ limit: Int) -> Int { limit <= 0 ? 0 : Int(next() % UInt64(limit)) }
  mutating func pick<T>(_ values: [T]) -> T { values[below(values.count)] }
}

/// Everything JSONDecoder sees in a document.
private indirect enum Tree: Decodable {
  case leaf
  case array([Tree])
  case object([String: Tree])

  private struct Key: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  init(from decoder: any Decoder) throws {
    if let fields = try? decoder.container(keyedBy: Key.self) {
      var result: [String: Tree] = [:]
      for key in fields.allKeys { result[key.stringValue] = try fields.decode(Tree.self, forKey: key) }
      self = .object(result)
    } else if var items = try? decoder.unkeyedContainer() {
      var result: [Tree] = []
      while !items.isAtEnd { result.append(try items.decode(Tree.self)) }
      self = .array(result)
    } else {
      let value = try decoder.singleValueContainer()
      if !value.decodeNil(), (try? value.decode(Bool.self)) == nil,
        (try? value.decode(String.self)) == nil
      {
        _ = try value.decode(Double.self)
      }
      self = .leaf
    }
  }

  var measure: (values: Int, depth: Int) {
    let children: [Tree]
    switch self {
    case .leaf: return (1, 0)
    case .array(let items): children = items
    case .object(let fields): children = Array(fields.values)
    }
    var result = (values: 1, depth: 1)
    for child in children {
      let inner = child.measure
      result.values += inner.values
      result.depth = max(result.depth, inner.depth + 1)
    }
    return result
  }

  /// The first array that is longer than its key allows.
  func over(_ limits: [String: Int], words: [String: Int], key: String = "") -> String? {
    switch self {
    case .leaf: return nil
    case .array(let items):
      if let limit = limits[key], items.count > limit { return "\(key) has \(items.count) items" }
      return items.lazy.compactMap { $0.over(limits, words: words) }.first
    case .object(let fields):
      return fields.lazy.compactMap { $0.value.over(limits, words: words, key: $0.key) }.first
    }
  }
}

/// A reply shaped like the app's: typed lists, everything else skipped.
private struct Shape: Decodable {
  struct Item: Decodable {}
  let apps: [Item]?
  let permissions: [Item]?
  let activities: [Item]?
  let files: [Item]?
  let displays: [Item]?
  let features: [String]?
}

private let limits = ["apps": 3, "permissions": 2, "activities": 2, "files": 2, "displays": 2, "features": 3]
private let words = ["features": 8]

private let keys = [
  "apps", "permissions", "activities", "files", "displays", "features", "v", "ok", "a", "appsx",
  "app", "APPS", "apps ", "é", "apps\u{301}", "apps\u{0}", "", "😀", "a/b", "a\"b", "a\\b",
]

private let numbers = [
  "0", "-0", "1", "-1", "12345678901234567890", "1.5", "-1.5e+10", "1E5", "2e-7", "0.0", "1e308",
]

private let oddities = [
  "01", "+1", "1.", ".5", "--1", "1..2", "1e", "-", "NaN", "Infinity", "1e999", "0x10", "tru",
  "nulll", "True", "'a'", "/**/", ",", ":", "[", "]", "{", "}", "\"", "\\", "\u{FEFF}",
]

private func space(_ random: inout Random, _ output: inout [UInt8]) {
  guard random.below(5) == 0 else { return }
  for _ in 0...random.below(3) { output.append(random.pick([9, 10, 13, 32])) }
}

private func string(_ text: String, _ random: inout Random, _ output: inout [UInt8]) {
  output.append(34)
  let style = random.below(6)
  for scalar in text.unicodeScalars {
    let value = Int(scalar.value)
    let escape = value < 32 || value == 34 || value == 92 || (style == 0 && random.below(3) == 0)
    if value == 47 && random.below(3) == 0 {
      output += Array("\\/".utf8)
    } else if !escape {
      output += Array(String(scalar).utf8)
    } else if (value == 34 || value == 92) && random.below(2) == 0 {
      output.append(92)
      output.append(UInt8(value))
    } else {
      for unit in String(scalar).utf16 {
        let hex = String(unit, radix: 16)
        let padded = String(repeating: "0", count: 4 - hex.count) + hex
        output += Array("\\u\(random.below(2) == 0 ? padded : padded.uppercased())".utf8)
      }
    }
  }
  if style == 1 {
    output += Array(
      random.pick([
        "\\n", "\\t", "\\b", "\\f", "\\r", "\\/", "\\\\", "\\\"", "\\ud83d\\ude00", "\\ud800",
        "\\udc00", "\\ud800\\u0041", "\\x", "\\u12", "\\u0000", "[", "]", "{", "}", ",", ":",
      ]).utf8)
  }
  output.append(34)
}

private func value(_ random: inout Random, _ output: inout [UInt8], depth: Int, budget: inout Int) {
  space(&random, &output)
  budget -= 1
  let kind = budget <= 0 || depth > 7 ? random.below(3) : random.below(9)
  switch kind {
  case 0: output += Array(random.pick(numbers).utf8)
  case 1: output += Array(random.pick(["true", "false", "null"]).utf8)
  case 2: string(random.pick(keys), &random, &output)
  case 3, 4, 5:
    output.append(91)
    for i in 0..<random.below(6) {
      if i > 0 { output.append(44) }
      value(&random, &output, depth: depth + 1, budget: &budget)
    }
    space(&random, &output)
    output.append(93)
  default:
    output.append(123)
    var last = ""
    for i in 0..<random.below(6) {
      if i > 0 { output.append(44) }
      space(&random, &output)
      let key = i > 0 && random.below(5) == 0 ? last : random.pick(keys)
      last = key
      string(key, &random, &output)
      space(&random, &output)
      output.append(58)
      value(&random, &output, depth: depth + 1, budget: &budget)
    }
    space(&random, &output)
    output.append(125)
  }
  space(&random, &output)
}

private func document(_ random: inout Random) -> [UInt8] {
  var output: [UInt8] = []
  var budget = 1 + random.below(60)
  if random.below(30) == 0 {
    // Deep nesting around both limits.
    let depth = random.pick([1, 2, 31, 62, 63, 64, 65, 66, 127, 511, 512, 513, 600])
    let object = random.below(2) == 0
    for _ in 0..<depth { output += Array((object ? "{\"apps\":" : "[").utf8) }
    output += Array("1".utf8)
    for _ in 0..<depth { output.append(object ? 125 : 93) }
  } else if random.below(200) == 0 {
    // Many shallow containers, which must still be decoded.
    output = Array(("[" + String(repeating: "[],{},", count: 300) + "0]").utf8)
  } else {
    value(&random, &output, depth: 0, budget: &budget)
  }
  guard random.below(2) == 0 else { return output }
  for _ in 0...random.below(3) {
    if output.isEmpty { break }
    let at = random.below(output.count)
    switch random.below(9) {
    case 0: output.removeLast(output.count - at)
    case 1: output.remove(at: at)
    case 2: output[at] = UInt8(truncatingIfNeeded: random.next())
    case 3: output[at] = random.pick(Array("[]{},:\"\\ 0eE.+-u".utf8))
    case 4: output.insert(contentsOf: Array(random.pick(oddities).utf8), at: at)
    case 5: output += Array(random.pick(oddities + ["[]", "{}", "0", " ", "\u{0}"]).utf8)
    case 6:
      let end = at + random.below(output.count - at)
      output.insert(contentsOf: output[at...end], at: random.below(output.count))
    case 7:
      output.insert(
        contentsOf: random.pick([[0], [11], [12], [0xC2, 0xA0], [0xFF], [0xC0, 0xAF], [0xED, 0xA0, 0x80]]),
        at: at)
    default:
      // Another encoding that the decoder may detect.
      let text = String(decoding: output, as: UTF8.self)
      let encoding: String.Encoding = random.pick([
        .utf16, .utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian,
      ])
      output =
        random.below(2) == 0
        ? [0xEF, 0xBB, 0xBF] + output : [UInt8](text.data(using: encoding) ?? Data())
    }
  }
  return output
}

@main
private struct JSONScanFuzz {
  static func main() {
    let arguments = CommandLine.arguments
    let from = UInt64(arguments.dropFirst().first ?? "0") ?? 0
    let count = UInt64(arguments.dropFirst(2).first ?? "100000") ?? 100_000
    var found: [String: (count: Int, seed: UInt64, bytes: [UInt8])] = [:]
    var both = 0
    var neither = 0
    var deep = 0
    func note(_ kind: String, _ seed: UInt64, _ bytes: [UInt8]) {
      let old = found[kind]
      // Keep the shortest example of each kind.
      let better = old == nil || bytes.count < old!.bytes.count
      found[kind] = ((old?.count ?? 0) + 1, better ? seed : old!.seed, better ? bytes : old!.bytes)
    }
    let decoder = JSONDecoder()
    for seed in from..<(from + count) {
      var random = Random(seed)
      let bytes = document(&random)
      let data = Data(bytes)
      let plain = try? JSONScan.read(data)
      // The app never decodes a document the scan refuses. Comparing the two still needs the
      // decoder's answer for one, but JSONDecoder can trap when nesting passes its limit of 512.
      // A refused document with that many containers is left alone.
      if plain == nil && bytes.count(where: { $0 == 91 || $0 == 123 }) > 512 {
        deep += 1
        continue
      }
      var tree: Tree?
      if plain != nil {
        do {
          let checked = try CheckedJSON(data, bytes: data.count)
          tree = try? checked.decode(Tree.self)
        } catch {
          note("GUARD refused a document the scan accepts", seed, bytes)
        }
      } else {
        tree = try? decoder.decode(Tree.self, from: data)
      }
      if let plain {
        if let tree {
          both += 1
          let decoded = tree.measure
          if decoded.values > plain.values { note("UNDERCOUNT values", seed, bytes) }
          if decoded.depth > plain.depth { note("UNDERCOUNT depth", seed, bytes) }
          if case .array(let items) = tree {
            if items.count > plain.arrayLength ?? -1 { note("UNDERCOUNT top array", seed, bytes) }
          }
        }
      } else if let tree {
        let deep = tree.measure.depth > 64
        if !deep {
          let first = bytes.first ?? 0
          let trailing = String(decoding: bytes, as: UTF8.self).contains(#/,(?:\r\n|[\t\n\r ])*[\]}]/#)
          let kind =
            first == 0xEF ? "byte order mark" : first >= 0xFE || bytes.prefix(4).contains(0)
            ? "UTF-16 or UTF-32" : trailing ? "trailing comma"
            : (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) == nil
              ? "only in values JSONDecoder never reads" : "other"
          note("STRICTER than the decoder: \(kind)", seed, bytes)
        }
      } else {
        neither += 1
      }
      // The limits the app applies.
      do {
        let scan = try JSONScan.read(data, arrays: limits, wordBytes: words)
        if let tree, let over = tree.over(limits, words: words) {
          note("LIMIT PASSED but decoded \(over.split(separator: " ")[0])", seed, bytes)
        }
        if let shape = try? decoder.decode(Shape.self, from: data) {
          let lists: [(String, Int?)] = [
            ("apps", shape.apps?.count), ("permissions", shape.permissions?.count),
            ("activities", shape.activities?.count), ("files", shape.files?.count),
            ("displays", shape.displays?.count), ("features", shape.features?.count),
          ]
          for (name, length) in lists where (length ?? 0) > limits[name]! {
            note("LIMIT PASSED in the typed shape: \(name)", seed, bytes)
          }
          if shape.features?.contains(where: { $0.utf8.count > 8 }) == true {
            note("WORD LIMIT PASSED", seed, bytes)
          }
        }
        _ = scan
      } catch {}
      if plain != nil, tree == nil, (try? decoder.decode(Shape.self, from: data)) == nil {
        note("looser than the decoder (decode then fails)", seed, bytes)
      }
    }
    print("DONE from=\(from) count=\(count) both=\(both) neither=\(neither) deep=\(deep)")
    for (kind, entry) in found.sorted(by: { $0.key < $1.key }) {
      let hex = entry.bytes.prefix(200).map { String(format: "%02x", $0) }.joined()
      print(
        "\(kind): cases=\(entry.count) seed=\(entry.seed) length=\(entry.bytes.count) "
          + "text=\(String(decoding: entry.bytes.prefix(160), as: UTF8.self).debugDescription) hex=\(hex)")
    }
  }
}
