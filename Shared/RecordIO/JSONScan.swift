import Foundation

/// Count containers and their contents before Foundation allocates a decoding tree.
/// The decoder still checks scalar syntax, UTF-8 and the schema.
package struct JSONScan: Sendable {
  package enum Failure: LocalizedError {
    case malformed, tooLarge

    package var errorDescription: String? {
      switch self {
      case .malformed: "The data is incomplete or has a formatting error."
      case .tooLarge: "The data is too large or nested too deeply to read."
      }
    }
  }

  package let bytes: Int
  package private(set) var depth = 0
  package private(set) var values = 0
  package private(set) var arrayLength: Int?

  @discardableResult
  package static func read(
    _ data: Data, arrays: [String: Int] = [:], wordBytes: [String: Int] = [:],
    maxValues: Int = .max, maxArray: Int = .max, maxKeys: Int = .max,
    maxAssociations: Int = .max
  ) throws -> Self {
    try data.withUnsafeBytes { raw in
      var reader = Reader(
        input: raw.bindMemory(to: UInt8.self), arrays: arrays, wordBytes: wordBytes,
        maxValues: maxValues, maxArray: maxArray, maxKeys: maxKeys, remaining: maxAssociations,
        keyBytes: arrays.keys.map { $0.utf8.count }.max() ?? 0, result: Self(bytes: data.count))
      try reader.value(depth: 0)
      guard reader.next() == nil else { throw Failure.malformed }
      return reader.result
    }
  }

  private struct Reader {
    let input: UnsafeBufferPointer<UInt8>
    let arrays: [String: Int]
    let wordBytes: [String: Int]
    let maxValues: Int
    let maxArray: Int
    let maxKeys: Int
    var remaining: Int
    let keyBytes: Int
    var result: JSONScan
    var index = 0

    mutating func next() -> UInt8? {
      while index < input.count {
        switch input[index] {
        case 9, 10, 13, 32: index += 1
        default: return input[index]
        }
      }
      return nil
    }

    mutating func value(depth: Int, key: String = "", stringLimit: Int = .max) throws {
      guard let byte = next() else { throw Failure.malformed }
      guard result.values < maxValues else { throw Failure.tooLarge }
      result.values += 1
      // Optional guest collections can be absent or null. A named collection
      // is a flat array of records (or feature strings), never an object.
      if arrays[key] != nil, byte != 91 && byte != 110 { throw Failure.malformed }
      switch byte {
      case 34:
        _ = try string(limit: stringLimit)
      case 91, 123:
        guard depth < 64 else { throw Failure.tooLarge }
        result.depth = max(result.depth, depth + 1)
        index += 1
        let array = byte == 91
        let end: UInt8 = array ? 93 : 125
        let limit = arrays[key] ?? maxArray
        let words = wordBytes[key] ?? .max
        var count = 0
        if next() != end {
          while true {
            if array {
              guard count < limit else { throw Failure.tooLarge }
              if arrays[key] != nil, next() == 91 { throw Failure.malformed }
              guard remaining > 0 else { throw Failure.tooLarge }
              remaining -= 1
              try value(depth: depth + 1, stringLimit: words)
            } else {
              guard depth != 0 || count < maxKeys else { throw Failure.tooLarge }
              guard next() == 34 else { throw Failure.malformed }
              let name = try string(key: !arrays.isEmpty)
              guard next() == 58 else { throw Failure.malformed }
              index += 1
              try value(depth: depth + 1, key: name)
            }
            count += 1
            if next() == end { break }
            guard next() == 44 else { throw Failure.malformed }
            index += 1
          }
        }
        if array && depth == 0 { result.arrayLength = count }
        index += 1
      case 116, 102, 110:
        let literal = byte == 116 ? "true" : byte == 102 ? "false" : "null"
        guard input[index...].starts(with: literal.utf8) else { throw Failure.malformed }
        index += literal.utf8.count
      default:
        let start = index
        scalar: while index < input.count {
          switch input[index] {
          case 43, 45, 46, 48...57, 69, 101:
            index += 1
          default: break scalar
          }
        }
        guard index > start, (48...57).contains(input[index - 1]) else { throw Failure.malformed }
      }
    }

    // Only retain possible ASCII field names. Escaped names must match the
    // same rules as their literal spellings. Count decoded UTF-8 bytes.
    mutating func string(key: Bool = false, limit: Int = .max) throws -> String {
      index += 1
      var name = ""
      var length = 0
      while index < input.count {
        var byte = input[index]
        index += 1
        if byte == 34 { return name }
        guard byte >= 32 else { throw Failure.malformed }
        var width = 1
        if byte == 92 {
          guard index < input.count else { throw Failure.malformed }
          byte = input[index]
          index += 1
          if byte == 117 {
            var code = try hex()
            if (0xd800...0xdbff).contains(code) {
              guard index + 2 <= input.count, input[index] == 92, input[index + 1] == 117
              else { throw Failure.malformed }
              index += 2
              guard (0xdc00...0xdfff).contains(try hex()) else { throw Failure.malformed }
              code = 0x10000
            }
            width = code < 128 ? 1 : code < 2048 ? 2 : code < 65536 ? 3 : 4
            byte = UInt8(clamping: code)
          } else {
            guard [34, 47, 92, 98, 102, 110, 114, 116].contains(byte) else { throw Failure.malformed }
            byte = 0
          }
        }
        length += width
        guard length <= limit else { throw Failure.tooLarge }
        if key && length <= keyBytes + 1 {
          name.unicodeScalars.append(Unicode.Scalar(byte))
        }
      }
      throw Failure.malformed
    }

    mutating func hex() throws -> Int {
      guard index + 4 <= input.count else { throw Failure.malformed }
      var code = 0
      for byte in input[index..<(index + 4)] {
        code *= 16
        switch byte {
        case 48...57: code += Int(byte) - 48
        case 65...70: code += Int(byte) - 55
        case 97...102: code += Int(byte) - 87
        default: throw Failure.malformed
        }
      }
      index += 4
      return code
    }
  }
}
