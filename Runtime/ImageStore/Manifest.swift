import CryptoKit
import Foundation
import RecordIO

/// The signed bytes themselves, so a later run can check them against the pinned keys.
struct InstalledRecord: Codable, Sendable {
  let manifest: Data
  let signature: Data

  func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return try encoder.encode(self)
  }
}

struct Manifest: Sendable {
  static let maxBytes = 16 << 20
  static let maxSignature = 1024
  static let names = [
    "boot.img", "init_boot.img", "super.img", "userdata.img", "vbmeta.img",
    "vbmeta_system.img", "vbmeta_system_dlkm.img", "vbmeta_vendor_dlkm.img", "vendor_boot.img",
  ]

  struct Chunk: Equatable, Sendable {
    let size: Int
    let compressedSize: Int
    let digest: String
  }

  enum Extent: Sendable {
    case hole(Int)
    case data(Chunk)
    // Only the local assembly plan can keep bytes from a verified clone.
    case retained(Int)
  }

  struct Image: Sendable {
    let name: String
    let size: Int
    let digest: String
    let extents: [Extent]

    /// A digest in the manifest names the compressed bytes. Comparing both signed
    /// descriptions is useful only after verifying the old image as a whole.
    func changes(from previous: Image) -> Image? {
      guard size == previous.size, extents.count == previous.extents.count else { return nil }
      var changes = extents
      var shared = false
      for (index, extent) in extents.enumerated() {
        switch (previous.extents[index], extent) {
        case (.hole(let old), .hole(let new)) where old == new:
          continue
        case (.hole(let old), .data(let new)) where old == new.size:
          continue
        case (.data(let old), .data(let new)) where old.size == new.size:
          if old == new {
            changes[index] = .retained(new.size)
            shared = true
          }
        default:
          // Seeking past a new hole would leave old data in a cloned file.
          return nil
        }
      }
      guard shared else { return nil }
      return Image(name: name, size: size, digest: digest, extents: changes)
    }
  }

  let record: InstalledRecord
  let release: ImageRelease
  let images: [Image]

  /// Pass no app version for images that are already installed.
  init(bytes: Data, signature: Data, keys: [P256.Signing.PublicKey], appVersion: String?) throws {
    guard bytes.count <= Self.maxBytes, signature.count <= Self.maxSignature else {
      throw ImageStoreError.tooLarge
    }
    guard let signed = try? P256.Signing.ECDSASignature(derRepresentation: signature),
      keys.contains(where: { $0.isValidSignature(signed, for: bytes) })
    else { throw ImageStoreError.badSignature }

    typealias Object = [String: Any]
    let invalid = ImageStoreError.badManifest
    // JSONDecoder also accepts 1.0 for Int. The package requires JSON integers.
    func integer(_ value: Any?, upTo limit: Int) throws -> Int {
      guard let number = value as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID(),
        ["s", "i", "l", "q", "Q"].contains(String(cString: number.objCType)),
        let result = Int(exactly: number), (1...limit).contains(result)
      else { throw invalid }
      return result
    }

    func digest(_ value: Any?) throws -> String {
      guard let hex = value as? String, hex.utf8.count == 64,
        hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { throw invalid }
      return hex
    }

    guard let document = try? CheckedJSON(bytes, bytes: Self.maxBytes),
      Self.isStrictJSON(bytes), let json = try? document.object(),
      json["kind"] as? String == "emulatte-android-image",
      try integer(json["format"], upTo: 1) == 1,
      json["architecture"] as? String == "arm64", json["compression"] as? String == "xz",
      let version = json["version"] as? String, (1...64).contains(version.unicodeScalars.count),
      version.unicodeScalars.allSatisfy(Self.printable),
      let minimum = json["minimumAppVersion"] as? String,
      let files = json["files"] as? [Object], files.count == Self.names.count
    else { throw invalid }
    let sequence = try integer(json["sequence"], upTo: 1 << 53)
    let replaceable = try integer(json["minimumReplaceableSequence"], upTo: sequence)
    guard let facts = json["android"] as? Object, let patch = facts["securityPatch"] as? Object
    else { throw invalid }
    func date(_ name: String) throws -> String {
      guard let text = patch[name] as? String,
        text.wholeMatch(of: /[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])/) != nil
      else { throw invalid }
      return text
    }
    let android = AndroidFacts(
      avbKeySha256: try digest(facts["avbKeySha256"]),
      fingerprint: try Self.fingerprint(facts["fingerprint"]),
      rollbackIndex: try integer(facts["rollbackIndex"], upTo: 1 << 53),
      securityPatch: .init(system: try date("system"), vendor: try date("vendor"), boot: try date("boot")))
    let stride = try integer(json["chunkSize"], upTo: 256 << 20)
    let required = try Self.components(minimum)
    let current = try appVersion.map(Self.components)
    var hashes = [String: String]()
    var images = [Image]()
    var unique = [String: Chunk]()
    var listing = ""
    for name in Self.names {
      try Task.checkCancellation()
      guard let file = files.first(where: { $0["name"] as? String == name }),
        let entries = file["chunks"] as? [Object]
      else { throw invalid }
      let size = try integer(file["size"], upTo: 1 << 40)
      guard entries.count == (size - 1) / stride + 1 else { throw invalid }
      let hash = try digest(file["sha256"])
      hashes[name] = hash
      listing += "\(name)\0\(hash)\n"
      var extents = [Extent]()
      for (index, entry) in entries.enumerated() {
        try Task.checkCancellation()
        let expected = min(stride, size - index * stride)
        guard try integer(entry["size"], upTo: expected) == expected else { throw invalid }
        if let zero = entry["zero"] {
          guard let flag = zero as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
            flag.boolValue
          else { throw invalid }
          extents.append(.hole(expected))
        } else {
          let chunk = Chunk(
            size: expected,
            compressedSize: try integer(entry["compressedSize"], upTo: expected + expected / 64 + 4096),
            digest: try digest(entry["compressedSha256"]))
          if let previous = unique[chunk.digest] {
            guard previous == chunk else { throw invalid }
          } else {
            unique[chunk.digest] = chunk
          }
          extents.append(.data(chunk))
        }
      }
      images.append(Image(name: name, size: size, digest: hash, extents: extents))
    }
    let identity = SHA256.hash(data: Data(listing.utf8)).hex
    guard json["identity"] as? String == identity else { throw invalid }
    if let current, current.lexicographicallyPrecedes(required, by: { a, b in
      a.count == b.count ? a < b : a.count < b.count
    }) {
      throw ImageStoreError.updateRequired(minimum)
    }
    record = InstalledRecord(manifest: bytes, signature: signature)
    release = ImageRelease(
      version: version, sequence: sequence, identity: identity, hashes: hashes, android: android,
      minimumReplaceableSequence: replaceable)
    self.images = images
  }

  // Foundation accepts trailing commas and a byte order mark, and can auto-detect UTF-16 or UTF-32.
  // None is valid in the signed UTF-8 package. It also keeps the first of two
  // equal names, while the reference verifier keeps the last, so refuse both.
  private static func isStrictJSON(_ bytes: Data) -> Bool {
    guard String(data: bytes, encoding: .utf8) != nil, !bytes.starts(with: [0xef, 0xbb, 0xbf])
    else { return false }
    var quoted = false
    var escaped = false
    var comma = false
    var text = bytes.startIndex..<bytes.startIndex
    var names = [Set<String>]()
    for index in bytes.indices {
      let byte = bytes[index]
      if byte == 0 { return false }
      if quoted {
        if escaped { escaped = false }
        else if byte == 92 { escaped = true }
        else if byte == 34 {
          quoted = false
          text = text.lowerBound..<index + 1
        }
      } else {
        switch byte {
        case 9, 10, 13, 32: continue
        case 34:
          quoted = true
          text = index..<index
        case 58:
          guard !names.isEmpty,
            let name = try? CheckedJSON(bytes[text], bytes: maxBytes).decode(String.self),
            names[names.count - 1].insert(name).inserted
          else { return false }
        case 123: names.append([])
        case 93, 125:
          if comma { return false }
          if byte == 125 { _ = names.popLast() }
        default: break
        }
        comma = byte == 44
      }
    }
    return true
  }

  private static func fingerprint(_ value: Any?) throws -> String {
    guard let text = value as? String, AndroidFacts.isFingerprint(text)
    else { throw ImageStoreError.badManifest }
    return text
  }

  private static func printable(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator:
      return false
    case .spaceSeparator: return scalar == " "
    default: return true
    }
  }

  private static func components(_ version: String) throws -> [String] {
    let parts = version.split(separator: ".", maxSplits: 4, omittingEmptySubsequences: false)
    guard (1...4).contains(parts.count) else { throw ImageStoreError.badManifest }
    var result = Array(repeating: "", count: 4)
    for (index, part) in parts.enumerated() {
      guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) })
      else { throw ImageStoreError.badManifest }
      result[index] = String(part.drop(while: { $0 == "0" }))
    }
    return result
  }
}

extension SHA256.Digest {
  var hex: String { map { String(format: "%02x", $0) }.joined() }
}
