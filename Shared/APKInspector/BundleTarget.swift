import Foundation

/// Offline inspection uses bundletool's defaults when no guest capabilities are available.
struct BundleTarget {
  var glExtensions: [String] = []
  var deviceTier: UInt64 = 0

  // Bundletool 1.18.3 commands.proto: variant = 1, apk_set = 2, apk_description = 2.
  // Ignore standalone variants. Every split must belong to a variant before we drop any.
  static func selectVariant(
    _ table: ProtoMessage, candidates: inout [ZipEntry], sdk: Int, languages: [String],
    skipped: inout [String]
  ) throws {
    let paths = Set(candidates.map(\.path))
    var listed = Set<String>()
    var variants: [(minimum: UInt64, descriptions: [ProtoMessage])] = []
    for variant in try table.messages(1) {
      let descriptions = try variant.messages(2).flatMap { try $0.messages(2) }
      let splits = try descriptions.filter { try $0.string(2)?.hasPrefix("splits/") == true }
      guard !splits.isEmpty else { continue }
      // VariantTargeting.sdk_version_targeting.value.min is a wrapped integer.
      guard let targeting = try variant.messages(1).first, targeting.fields == [1],
        let sdkTarget = try targeting.messages(1).first,
        let value = try sdkTarget.messages(1).first,
        let minimum = try value.messages(1).first?.varint(1)
      else { return }  // Leave ambiguous variants to the multiple-base check.
      for split in splits {
        guard let path = try split.string(2), paths.contains(path), listed.insert(path).inserted
        else { throw PackageError.malformed("Invalid split paths in toc.pb.") }
      }
      variants.append((minimum, splits))
    }
    guard !variants.isEmpty, paths == listed else { return }
    let supported = variants.filter { $0.minimum <= sdk }
    guard let best = supported.map(\.minimum).max() else {
      throw PackageError.malformed("No APK variant supports Android API \(sdk).")
    }
    let matches = supported.filter { $0.minimum == best }
    guard matches.count == 1 else {
      throw PackageError.malformed("Multiple APK variants match Android API \(sdk).")
    }
    let preferred = Set(languages.compactMap {
      $0.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { currentCode(String($0)) }
    })
    var selected = Set<String>()
    for description in matches[0].descriptions {
      guard let path = try description.string(2) else { throw PackageError.noBaseAPK }
      // ApkTargeting.language_targeting = 3, SplitApkMetadata.split_id = 1.
      if let language = try description.messages(1).first?.messages(3).first,
        try skipLanguage(language, preferred: preferred),
        let id = try description.messages(3).first?.string(1), !id.isEmpty
      {
        skipped.append(id)
      } else {
        selected.insert(path)
      }
    }
    candidates.removeAll { !selected.contains($0.path) }
  }

  private static func skipLanguage(_ target: ProtoMessage, preferred: Set<String>) throws -> Bool {
    if target.hasContent(1) {
      return try preferred.isDisjoint(with: target.strings(1).map(currentCode))
    }
    // Bundletool's other_lang assets are needed if any preferred language lacks its own split.
    guard !preferred.isEmpty, target.hasContent(2) else { return false }
    return try preferred.isSubset(of: target.strings(2).map(currentCode))
  }

  /// Android and its build tools still use codes that ISO 639 replaced for these languages.
  private static let replacedCodes = ["iw": "he", "in": "id", "ji": "yi"]

  static func currentCode(_ language: String) -> String {
    let code = language.lowercased()
    return replacedCodes[code] ?? code
  }

  /// Only choose a configuration when the table describes a supported targeting dimension.
  /// Other packs stay blocked, as do incomplete sets without a matching configuration.
  func assetConfiguration(_ descriptions: [ProtoMessage]) throws -> Int? {
    var chosen: Int?
    var dimension: UInt64?
    for (index, description) in descriptions.enumerated() {
      guard let metadata = try description.messages(7).first,
        let target = try description.messages(1).first
      else { return nil }
      let fields = target.fields.subtracting([5])  // min SDK is checked on the APK manifests.
      if metadata.varint(2) == 1 {
        guard fields.isEmpty else { return nil }
        continue
      }
      guard fields.count == 1, let field = fields.first, dimension == nil || dimension == field,
        let choice = try target.messages(field).first
      else { return nil }
      dimension = field
      let matches: Bool
      switch field {
      case 6:  // TextureCompressionFormat.ASTC = 9. Empty values denote the fallback.
        let formats = try choice.messages(1)
        let others = try choice.messages(2)
        guard !(formats + others).isEmpty,
          (formats + others).allSatisfy({ $0.varint(1) == 9 })
        else { return nil }
        let astc = glExtensions.contains("GL_KHR_texture_compression_astc_ldr")
        matches = astc == !formats.isEmpty
      case 9:  // DeviceTierTargeting.value = 3. An empty wrapper represents tier zero.
        matches = try choice.messages(3).contains { ($0.varint(1) ?? 0) == deviceTier }
      default: return nil
      }
      if matches {
        guard chosen == nil else { return nil }
        chosen = index
      }
    }
    return chosen
  }
}

/// The few protocol buffer features needed to read toc.pb.
struct ProtoMessage {
  private var varints: [UInt64: UInt64] = [:]
  private var values: [UInt64: [[UInt8]]] = [:]

  var fields: Set<UInt64> { Set(values.keys).union(varints.keys) }

  init(_ bytes: [UInt8]) throws {
    var cursor = ByteCursor(bytes)
    while cursor.remaining > 0 {
      let key = try Self.readVarint(&cursor)
      guard key >> 3 != 0 else { throw PackageError.malformed("Invalid field in toc.pb.") }
      switch key & 7 {
      case 0: varints[key >> 3] = try Self.readVarint(&cursor)
      case 1: try cursor.skip(8)
      case 2:
        guard let count = Int(exactly: try Self.readVarint(&cursor)) else {
          throw PackageError.malformed("Invalid length in toc.pb.")
        }
        values[key >> 3, default: []].append(Array(try cursor.slice(count)))
      case 5: try cursor.skip(4)
      default: throw PackageError.malformed("Invalid field in toc.pb.")
      }
    }
  }

  func varint(_ field: UInt64) -> UInt64? { varints[field] }

  func hasContent(_ field: UInt64) -> Bool {
    values[field, default: []].contains { !$0.isEmpty }
  }

  func messages(_ field: UInt64) throws -> [ProtoMessage] {
    try values[field, default: []].map { try ProtoMessage($0) }
  }

  func strings(_ field: UInt64) throws -> [String] {
    try values[field, default: []].map { bytes in
      guard let string = String(bytes: bytes, encoding: .utf8) else {
        throw PackageError.malformed("Invalid text in toc.pb.")
      }
      return string
    }
  }

  func string(_ field: UInt64) throws -> String? { try strings(field).last }

  private static func readVarint(_ cursor: inout ByteCursor) throws -> UInt64 {
    var value: UInt64 = 0
    for shift in stride(from: UInt64(0), to: 64, by: 7) {
      let byte = try cursor.u8()
      value |= UInt64(byte & 0x7F) << shift
      if byte & 0x80 == 0 { return value }
    }
    throw PackageError.malformed("Invalid number in toc.pb.")
  }
}
