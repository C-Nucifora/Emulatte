// Adapted from Avo by the Avo contributors, Apache-2.0.
// Modified for APKInspector. See ThirdParty/AvoPackages for source and changes.

import Foundation

/// The qualifiers of a resource configuration that matter for labels and icons.
struct ResourceConfig {
  static let densityAny: UInt16 = 0xFFFE
  static let densityNone: UInt16 = 0xFFFF

  var language = ""
  var region = ""
  var density: UInt16 = 0
  var sdkVersion: UInt16 = 0
  /// `uiMode & 0x30`: 0x20 means night.
  var night = false
  /// Any other qualifier (mcc, orientation, screen size, car mode, …).
  var hasOtherQualifiers = false

  init(bytes: [UInt8], at start: Int) throws(PackageError) {
    let cursor = ByteCursor(bytes)
    let size = Int(try cursor.u32(at: start))
    guard size >= 28, start + size <= bytes.count else {
      throw .malformed("Invalid Android resource configuration.")
    }
    func u8(_ offset: Int) throws(PackageError) -> UInt8 {
      offset + 1 <= size ? bytes[start + offset] : 0
    }
    func u16(_ offset: Int) throws(PackageError) -> UInt16 {
      offset + 2 <= size ? try cursor.u16(at: start + offset) : 0
    }

    let mcc = try u16(4)
    let mnc = try u16(6)
    // ResTable_config packs three-letter languages and numeric regions in two bytes.
    func localeCode(_ first: UInt8, _ second: UInt8, base: UInt8) -> String {
      guard first != 0 else { return "" }
      if first & 0x80 == 0 { return String(decoding: [first, second], as: UTF8.self) }
      let a = second & 0x1F
      let b = (first & 0x03) << 3 | second >> 5
      let c = (first & 0x7C) >> 2
      return String(decoding: [base + a, base + b, base + c], as: UTF8.self)
    }
    language = try BundleTarget.currentCode(localeCode(u8(8), u8(9), base: 97))
    region = try localeCode(u8(10), u8(11), base: 48)
    density = try u16(14)
    sdkVersion = try u16(24)
    let uiMode = try u8(29)
    night = uiMode & 0x30 == 0x20
    // mcc, mnc, screen sizes and dp widths, then the single-byte qualifiers
    // (orientation, touchscreen, keyboard, navigation, input flags, screen
    // layout, layout direction, color mode) and the ui mode type.
    var others = mcc | mnc | UInt16(uiMode & 0x0F)
    for offset in [20, 22, 30, 32, 34] { others |= try u16(offset) }
    for offset in [12, 13, 16, 17, 18, 28, 48, 49] { others |= UInt16(try u8(offset)) }
    hasOtherQualifiers = others != 0
  }
}

/// A parsed resources.arsc with lazy, per-id value lookup.
final class ResourceTable {
  private struct TypeChunk {
    let config: ResourceConfig
    let start: Int
    let end: Int
    let headerSize: Int
    let entryCount: Int
    let entriesStart: Int
    let flags: UInt8
  }

  private struct Package {
    var types: [UInt8: [TypeChunk]] = [:]
  }

  private let bytes: [UInt8]
  private var globalStrings: StringPool
  private var packages: [UInt8: Package] = [:]
  private let budget: InspectionBudget

  init(data: Data, budget: InspectionBudget) throws {
    self.budget = budget
    bytes = [UInt8](data)
    let cursor = ByteCursor(bytes)
    guard bytes.count >= 12, try cursor.u16(at: 0) == ChunkType.table.rawValue else {
      throw PackageError.malformed("Invalid Android resource table.")
    }
    let headerSize = Int(try cursor.u16(at: 2))
    let total = Int(try cursor.u32(at: 4))
    guard total == bytes.count, headerSize >= 12, headerSize <= total else {
      throw PackageError.malformed("Invalid resource table length.")
    }
    globalStrings = .empty

    var position = headerSize
    while position < total {
      let type = try cursor.u16(at: position)
      let size = Int(try cursor.u32(at: position + 4))
      let header = Int(try cursor.u16(at: position + 2))
      guard header >= 8, size >= header, size <= total - position else {
        throw PackageError.malformed("Invalid resource table chunk.")
      }
      switch ChunkType(rawValue: type) {
      case .stringPool:
        globalStrings = try StringPool(chunk: Array(bytes[position..<(position + size)]))
      case .tablePackage:
        try parsePackage(at: position, size: size)
      default:
        break
      }
      position += size
    }
  }

  private func parsePackage(at start: Int, size: Int) throws {
    let cursor = ByteCursor(bytes)
    let headerSize = Int(try cursor.u16(at: start + 2))
    guard headerSize >= 12, headerSize <= size,
      let id = UInt8(exactly: try cursor.u32(at: start + 8))
    else {
      throw PackageError.malformed("Invalid resource package header.")
    }
    let typeOffset = headerSize >= 288 ? Int(try cursor.u32(at: start + 284)) : 0
    // Taken out, not copied: a table can repeat one ID thousands of times.
    var package = packages.removeValue(forKey: id) ?? Package()
    var position = start + headerSize
    let end = start + size
    while position < end {
      let type = try cursor.u16(at: position)
      let chunkHeader = Int(try cursor.u16(at: position + 2))
      let chunkSize = Int(try cursor.u32(at: position + 4))
      guard chunkHeader >= 8, chunkSize >= chunkHeader, chunkSize <= end - position else {
        throw PackageError.malformed("Invalid resource package chunk.")
      }
      if ChunkType(rawValue: type) == .tableType {
        try budget.useTypeChunk()
        guard chunkHeader >= 48, let typeID = UInt8(exactly: Int(bytes[position + 8]) + typeOffset),
          try cursor.u32(at: position + 20) <= chunkHeader - 20
        else {
          throw PackageError.malformed("Invalid resource type header.")
        }
        let flags = bytes[position + 9]
        let entryCount = Int(try cursor.u32(at: position + 12))
        let entriesStart = Int(try cursor.u32(at: position + 16))
        let stride = flags & 0x02 == 0 ? 4 : 2
        guard flags & 0x03 != 0x03, entriesStart >= chunkHeader + entryCount * stride,
          entriesStart <= chunkSize
        else {
          throw PackageError.malformed("Invalid resource entry offsets.")
        }
        let config = try ResourceConfig(bytes: bytes, at: position + 20)
        package.types[typeID, default: []].append(
          TypeChunk(
            config: config, start: position, end: position + chunkSize, headerSize: chunkHeader,
            entryCount: entryCount, entriesStart: entriesStart, flags: flags))
      }
      position += chunkSize
    }
    packages[id] = package
  }

  /// Every configuration's value for a resource id (`0xPPTTEEEE`).
  func values(for id: UInt32) -> [(config: ResourceConfig, value: ResourceValue)] {
    let packageID = UInt8(id >> 24)
    let typeID = UInt8((id >> 16) & 0xFF)
    let entryIndex = Int(id & 0xFFFF)
    guard let chunks = packages[packageID]?.types[typeID] else { return [] }
    var result: [(ResourceConfig, ResourceValue)] = []
    for chunk in chunks {
      if let value = try? entryValue(chunk, index: entryIndex) {
        result.append((chunk.config, value))
      }
    }
    return result
  }

  private func entryValue(_ chunk: TypeChunk, index: Int) throws -> ResourceValue? {
    let cursor = ByteCursor(bytes)
    let table = chunk.start + chunk.headerSize
    var offset: Int?
    if chunk.flags & 0x01 != 0 {
      // Sparse: sorted (index, offset / 4) pairs.
      var low = 0
      var high = chunk.entryCount - 1
      while low <= high {
        let mid = (low + high) / 2
        let entry = Int(try cursor.u16(at: table + mid * 4))
        if entry == index {
          offset = Int(try cursor.u16(at: table + mid * 4 + 2)) * 4
          break
        }
        if entry < index { low = mid + 1 } else { high = mid - 1 }
      }
    } else {
      guard index < chunk.entryCount else { return nil }
      if chunk.flags & 0x02 != 0 {
        let raw = try cursor.u16(at: table + index * 2)
        offset = raw == 0xFFFF ? nil : Int(raw) * 4
      } else {
        let raw = try cursor.u32(at: table + index * 4)
        offset = raw == 0xFFFF_FFFF ? nil : Int(raw)
      }
    }
    guard let offset else { return nil }
    let entry = chunk.start + chunk.entriesStart + offset
    guard entry <= chunk.end - 8 else {
      throw PackageError.malformed("Resource entry exceeds its chunk.")
    }
    let sizeOrKey = try cursor.u16(at: entry)
    let flags = try cursor.u16(at: entry + 2)
    if flags & 0x08 != 0 {
      // Compact entry: key(16) flags(16, high byte = data type) data(32).
      return try ResourceValue.decode(
        type: UInt8(flags >> 8), data: try cursor.u32(at: entry + 4), strings: &globalStrings,
        budget: budget)
    }
    if flags & 0x01 != 0 { return .other(type: 0xFF, data: 0) }  // complex (style, array, plural)
    let value = entry + Int(sizeOrKey)
    guard sizeOrKey >= 8, value <= chunk.end - 8, try cursor.u16(at: value) == 8 else {
      throw PackageError.malformed("Invalid resource value.")
    }
    let dataType = bytes[value + 3]
    return try ResourceValue.decode(
      type: dataType, data: try cursor.u32(at: value + 4), strings: &globalStrings, budget: budget)
  }
}

/// Android splits can supply language and density configurations for base resources.
struct Resources {
  let tables: [ResourceTable]
  let guestSDK: Int

  init(archives: [ZipArchive], guestSDK: Int) throws {
    self.guestSDK = guestSDK
    tables = try archives.compactMap { archive in
      guard let entry = archive.entry("resources.arsc") else { return nil }
      return try ResourceTable(
        data: archive.data(of: entry, limit: PackageLimits.resourceTableBytes),
        budget: archive.budget)
    }
  }

  /// Follows references until a non-reference value, choosing configurations
  /// with `choose` at each step.
  func resolve(
    _ id: UInt32, choose: ([(config: ResourceConfig, value: ResourceValue)]) -> ResourceValue?
  )
    -> ResourceValue?
  {
    var current = id
    // AssetManager2::ResolveReference follows this many references after the first lookup. Each
    // one scans every chunk of the type, so a long chain would take quadratic time.
    for _ in 0...PackageLimits.referenceHops {
      let values = tables.flatMap { $0.values(for: current) }.filter {
        $0.config.sdkVersion <= guestSDK
      }
      guard let value = choose(values) else { return nil }
      guard case .reference(let next) = value, next != 0 else { return value }
      current = next
    }
    return nil
  }

  /// A string resource in the best language for `languages` (falls back to
  /// the default configuration, then English, then anything).
  func string(_ id: UInt32, languages: [String] = Locale.preferredLanguages) -> String? {
    let wanted = languages.map { $0.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }) }
    return resolve(id) { candidates in
      let plain = candidates.filter { !$0.config.hasOtherQualifiers && !$0.config.night }
      for components in wanted {
        guard let code = components.first else { continue }
        let language = BundleTarget.currentCode(String(code))
        let matches = plain.filter { $0.config.language == language }
        if let region = components.dropFirst().first(where: { $0.count == 2 || $0.count == 3 }),
          let exact = matches.first(where: { $0.config.region.lowercased() == region })
        {
          return exact.value
        }
        if let match = matches.first(where: { $0.config.region.isEmpty }) ?? matches.first {
          return match.value
        }
      }
      return
        (plain.first { $0.config.language.isEmpty } ?? plain.first { $0.config.language == "en" }
        ?? plain.first ?? candidates.first)?.value
    }?.stringValue
  }

  /// A drawable or mipmap: prefers an adaptive (anydpi-v26) definition when
  /// `adaptive` is set, otherwise the highest density bitmap.
  func drawable(_ id: UInt32, adaptive: Bool = true) -> ResourceValue? {
    resolve(id) { candidates in
      let usable = candidates.filter { !$0.config.night && !$0.config.hasOtherQualifiers }
      let pool = usable.isEmpty ? candidates : usable
      if adaptive,
        let xml = pool.first(where: {
          $0.config.density == ResourceConfig.densityAny
            && $0.value.stringValue?.hasSuffix(".xml") == true
        })
      {
        return xml.value
      }
      let ranked = pool.sorted { lhs, rhs in
        Self.densityRank(lhs.config.density) > Self.densityRank(rhs.config.density)
      }
      if !adaptive,
        let bitmap = ranked.first(where: { $0.value.stringValue?.hasSuffix(".xml") == false })
      {
        return bitmap.value
      }
      return ranked.first?.value
    }
  }

  private static func densityRank(_ density: UInt16) -> Int {
    switch density {
    case ResourceConfig.densityAny: 1
    case ResourceConfig.densityNone: 2
    case 0: 3  // default (mdpi)
    default: Int(density) + 10
    }
  }
}
