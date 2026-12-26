// Adapted from Avo by the Avo contributors, Apache-2.0.
// Modified for APKInspector. See ThirdParty/AvoPackages for source and changes.

import Foundation

// Android binary resource formats (frameworks/base/libs/androidfw/include/androidfw/ResourceTypes.h).

enum ChunkType: UInt16 {
  case stringPool = 0x0001
  case table = 0x0002
  case xml = 0x0003
  case xmlStartElement = 0x0102
  case xmlEndElement = 0x0103
  case xmlResourceMap = 0x0180
  case tablePackage = 0x0200
  case tableType = 0x0201
}

/// Android string pools contain UTF-8 or UTF-16 strings indexed by byte offset.
struct StringPool {
  private let bytes: [UInt8]
  private let offsetsStart: Int
  private let stringsStart: Int
  private let stringsEnd: Int
  private let utf8: Bool
  private var decoded: [Int: String] = [:]
  let count: Int

  static let empty = StringPool()

  private init() {
    bytes = []
    offsetsStart = 0
    stringsStart = 0
    stringsEnd = 0
    count = 0
    utf8 = true
  }

  init(chunk bytes: [UInt8]) throws(PackageError) {
    let cursor = ByteCursor(bytes)
    offsetsStart = Int(try cursor.u16(at: 2))
    count = Int(try cursor.u32(at: 8))
    let styles = Int(try cursor.u32(at: 12))
    utf8 = try cursor.u32(at: 16) & 0x100 != 0
    stringsStart = Int(try cursor.u32(at: 20))
    let stylesStart = Int(try cursor.u32(at: 24))
    stringsEnd = stylesStart == 0 ? bytes.count : stylesStart
    guard offsetsStart >= 28, offsetsStart + (count + styles) * 4 <= bytes.count,
      count == 0 || stringsStart >= offsetsStart + (count + styles) * 4,
      stringsStart <= stringsEnd, stringsEnd <= bytes.count
    else {
      throw .malformed("Invalid string pool.")
    }
    self.bytes = bytes
  }

  /// Decode only the strings referenced by the inspected resources. Returns nil for an invalid
  /// string and throws once the package has used up its text budget.
  mutating func string(_ index: UInt32, _ budget: InspectionBudget) throws(PackageError) -> String?
  {
    let i = Int(index)
    guard i < count, let offset = try? ByteCursor(bytes).u32(at: offsetsStart + i * 4) else {
      return nil
    }
    // Android counts a UTF-16 offset in code units, which drops an odd bit.
    let position = stringsStart + Int(utf8 ? offset : offset & ~1)
    if let cached = decoded[position] { return cached }
    guard position < stringsEnd, let bytes = try? encodedBytes(at: position) else { return nil }
    try budget.useString(bytes)
    guard let value = try? decode(at: position) else { return nil }
    decoded[position] = value
    return value
  }

  private func encodedBytes(at position: Int) throws(PackageError) -> Int {
    var cursor = ByteCursor(bytes, offset: position)
    if utf8 {
      _ = try lengthUTF8(&cursor)
      return try lengthUTF8(&cursor)
    }
    return try lengthUTF16(&cursor) * 2
  }

  private func decode(at position: Int) throws(PackageError) -> String {
    var cursor = ByteCursor(bytes, offset: position)
    if utf8 {
      _ = try lengthUTF8(&cursor)  // UTF-16 code unit count
      let length = try lengthUTF8(&cursor)
      guard cursor.offset + length < stringsEnd, bytes[cursor.offset + length] == 0 else {
        throw .malformed("Invalid UTF-8 string length.")
      }
      return String(decoding: try cursor.slice(length), as: UTF8.self)
    }
    let length = try lengthUTF16(&cursor)
    guard cursor.offset + length * 2 + 2 <= stringsEnd,
      try cursor.u16(at: cursor.offset + length * 2) == 0
    else {
      throw .malformed("Invalid UTF-16 string length.")
    }
    // Copy the checked range once. A string pool need not start on a UInt16 boundary.
    let encoded = try cursor.slice(length * 2)
    var units = [UInt16](repeating: 0, count: length)
    units.withUnsafeMutableBytes { $0.copyBytes(from: encoded) }
    #if _endian(big)
      for index in units.indices { units[index] = UInt16(littleEndian: units[index]) }
    #endif
    return String(decoding: units, as: UTF16.self)
  }

  private func lengthUTF8(_ cursor: inout ByteCursor) throws(PackageError) -> Int {
    let first = Int(try cursor.u8())
    return first & 0x80 != 0 ? (first & 0x7F) << 8 | Int(try cursor.u8()) : first
  }

  private func lengthUTF16(_ cursor: inout ByteCursor) throws(PackageError) -> Int {
    let first = Int(try cursor.u16())
    return first & 0x8000 != 0 ? (first & 0x7FFF) << 16 | Int(try cursor.u16()) : first
  }
}

/// A typed resource value (Res_value).
enum ResourceValue: Sendable, Equatable {
  case null
  case reference(UInt32)
  case attribute(UInt32)
  case string(String)
  case float(Float)
  case dimension(UInt32)
  case fraction(UInt32)
  case int(Int32)
  case bool(Bool)
  case color(UInt32)
  case other(type: UInt8, data: UInt32)

  static func decode(
    type: UInt8, data: UInt32, strings: inout StringPool, budget: InspectionBudget
  ) throws(PackageError) -> ResourceValue {
    switch type {
    case 0x00: .null
    case 0x01, 0x07: .reference(data)
    case 0x02, 0x08: .attribute(data)
    case 0x03: try strings.string(data, budget).map(ResourceValue.string) ?? .null
    case 0x04: .float(Float(bitPattern: data))
    case 0x05: .dimension(data)
    case 0x06: .fraction(data)
    case 0x10, 0x11: .int(Int32(bitPattern: data))
    case 0x12: .bool(data != 0)
    case 0x1C, 0x1D, 0x1E, 0x1F: .color(data)
    default: .other(type: type, data: data)
    }
  }

  var stringValue: String? {
    switch self {
    case .string(let s): s
    case .int(let i): String(i)
    case .bool(let b): String(b)
    case .float(let f): String(f)
    default: nil
    }
  }

  var intValue: Int64? {
    switch self {
    case .int(let i): Int64(i)
    case .string(let s): Int64(s)
    default: nil
    }
  }
}

/// An element of a binary XML document (AndroidManifest.xml, adaptive icons, vectors).
struct BinaryXMLElement: Sendable {
  struct Attribute: Sendable {
    let namespace: String?
    let name: String
    /// Framework attribute id (e.g. 0x0101021c for android:versionName). Obfuscated
    /// packages may strip names, so lookups prefer this.
    let resourceID: UInt32?
    let value: ResourceValue
  }

  let name: String
  let attributes: [Attribute]
  var children: [BinaryXMLElement]

  func attribute(_ name: String, id: UInt32? = nil) -> ResourceValue? {
    if let id, let match = attributes.first(where: { $0.resourceID == id }) { return match.value }
    return attributes.first { attribute in
      guard attribute.name == name else { return false }
      return attribute.namespace == nil
        || (id != nil && attribute.namespace == "http://schemas.android.com/apk/res/android")
    }?.value
  }

  func first(_ name: String) -> BinaryXMLElement? {
    children.first { $0.name == name }
  }
}

/// Framework attribute resource ids used when reading manifests and drawables.
enum AndroidAttribute {
  static let label: UInt32 = 0x0101_0001
  static let icon: UInt32 = 0x0101_0002
  static let name: UInt32 = 0x0101_0003
  static let hasCode: UInt32 = 0x0101_000C
  static let versionCode: UInt32 = 0x0101_021B
  static let versionName: UInt32 = 0x0101_021C
  static let minSdkVersion: UInt32 = 0x0101_020C
  static let targetSdkVersion: UInt32 = 0x0101_0270
  static let drawable: UInt32 = 0x0101_0199
  static let isFeatureSplit: UInt32 = 0x0101_055B
  static let versionCodeMajor: UInt32 = 0x0101_0576
  static let isSplitRequired: UInt32 = 0x0101_0591
  static let requiredSplitTypes: UInt32 = 0x0101_064E
  static let splitTypes: UInt32 = 0x0101_064F
}

enum BinaryXML {
  /// Manifests and adaptive icons need only the root and its immediate children.
  /// Track deeper elements by index so adversarial nesting never builds a recursive tree.
  static func parse(_ data: Data, budget: InspectionBudget = InspectionBudget()) throws
    -> BinaryXMLElement
  {
    let bytes = [UInt8](data)
    let cursor = ByteCursor(bytes)
    guard bytes.count >= 8, try cursor.u16(at: 0) == ChunkType.xml.rawValue,
      try cursor.u32(at: 4) == bytes.count
    else {
      throw PackageError.malformed("Invalid binary XML document.")
    }
    var position = Int(try cursor.u16(at: 2))
    guard position >= 8, position <= bytes.count else {
      throw PackageError.malformed("Invalid XML header.")
    }

    var strings = StringPool.empty
    var resourceMap: [UInt32] = []
    var stack: [(namespace: UInt32, name: UInt32)] = []
    var root: BinaryXMLElement?

    while position < bytes.count {
      let type = try cursor.u16(at: position)
      let header = Int(try cursor.u16(at: position + 2))
      let size = Int(try cursor.u32(at: position + 4))
      guard header >= 8, size >= header, size <= bytes.count - position else {
        throw PackageError.malformed("Invalid XML chunk size.")
      }
      let chunk = Array(bytes[position..<(position + size)])
      var body = ByteCursor(chunk, offset: header)
      switch ChunkType(rawValue: type) {
      case .stringPool:
        guard strings.count == 0, root == nil else {
          throw PackageError.malformed("Unexpected XML string pool.")
        }
        strings = try StringPool(chunk: chunk)
      case .xmlResourceMap:
        guard resourceMap.isEmpty, root == nil, body.remaining % 4 == 0,
          body.remaining / 4 <= strings.count
        else {
          throw PackageError.malformed("Invalid XML resource map.")
        }
        while body.remaining > 0 { resourceMap.append(try body.u32()) }
      case .xmlStartElement:
        let namespace = try body.u32()
        let nameIndex = try body.u32()
        try budget.useNodes(1)
        guard header >= 16, let name = try strings.string(nameIndex, budget), !name.isEmpty else {
          throw PackageError.malformed("Invalid XML element.")
        }
        let attributes = try readAttributes(
          &body, header: header, strings: &strings, resourceMap: resourceMap, budget: budget)
        if stack.isEmpty {
          guard root == nil else { throw PackageError.malformed("Multiple XML roots.") }
          root = BinaryXMLElement(name: name, attributes: attributes, children: [])
        } else if stack.count == 1 {
          root?.children.append(BinaryXMLElement(name: name, attributes: attributes, children: []))
        }
        stack.append((namespace, nameIndex))
      case .xmlEndElement:
        guard header >= 16, let start = stack.popLast(), try body.u32() == start.namespace,
          try body.u32() == start.name
        else {
          throw PackageError.malformed("Unbalanced XML elements.")
        }
      default:
        break
      }
      position += size
    }
    guard let root, stack.isEmpty else { throw PackageError.malformed("Incomplete XML document.") }
    return root
  }

  private static func readAttributes(
    _ body: inout ByteCursor, header: Int, strings: inout StringPool,
    resourceMap: [UInt32], budget: InspectionBudget
  ) throws -> [BinaryXMLElement.Attribute] {
    let start = Int(try body.u16())
    let stride = Int(try body.u16())
    let count = Int(try body.u16())
    guard start >= 20, stride >= 20, header + start + count * stride <= body.bytes.count else {
      throw PackageError.malformed("Invalid XML attribute table.")
    }
    try budget.useNodes(count)
    var attributes: [BinaryXMLElement.Attribute] = []
    var seen = Set<UInt32>()
    for i in 0..<count {
      var attribute = ByteCursor(body.bytes, offset: header + start + i * stride)
      let namespaceIndex = try attribute.u32()
      let nameIndex = try attribute.u32()
      let rawIndex = try attribute.u32()
      guard let name = try strings.string(nameIndex, budget), try attribute.u16() == 8, try attribute.u8() == 0
      else {
        throw PackageError.malformed("Invalid XML attribute.")
      }
      let type = try attribute.u8()
      let data = try attribute.u32()
      var value = try ResourceValue.decode(
        type: type, data: data, strings: &strings, budget: budget)
      if type == 3, value == .null { throw PackageError.malformed("Invalid XML string reference.") }
      let namespace =
        namespaceIndex == UInt32.max ? nil : try strings.string(namespaceIndex, budget)
      guard namespaceIndex == UInt32.max || namespace != nil else {
        throw PackageError.malformed("Invalid XML namespace.")
      }
      let id = Int(nameIndex) < resourceMap.count ? resourceMap[Int(nameIndex)] : nil
      // Android reads names without a namespace, such as package and split, from the raw text
      // even when there is a typed value.
      let named = namespace == nil && (id ?? 0) == 0
      if value == .null || named, rawIndex != UInt32.max,
        let raw = try strings.string(rawIndex, budget)
      {
        value = .string(raw)
      }
      // Android could read a different one of the two from the one we show. Zero means no ID.
      if let id, id != 0, !seen.insert(id).inserted {
        throw PackageError.malformed("An XML element has the attribute \(name) twice.")
      }
      attributes.append(.init(namespace: namespace, name: name, resourceID: id, value: value))
    }
    return attributes
  }
}
