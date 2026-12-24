import CryptoKit
import Foundation

public enum AppSourceCheckFailure: Sendable, Equatable {
  case damaged
  case unsigned
  case unsupportedScheme
  case otherSigner
  case oversizedBlock
  case notAnAPK
  case outdated

  var reason: String {
    switch self {
    case .damaged: "The file is damaged or incomplete."
    case .unsigned: "It has no APK signature."
    case .unsupportedScheme: "It has a kind of signature that Emulatte can't check."
    case .otherSigner: "It isn't signed with F-Droid's key."
    case .oversizedBlock: "Its signature data is too large."
    case .notAnAPK: "It isn't a plain Android app."
    case .outdated: "It is an outdated copy of F-Droid."
    }
  }
}

/// Checks who signed an APK by reading its APK Signing Block, scheme v2 and v3.
/// This does not verify the signature. Android does that at install, against the
/// certificate named in the block, so a file has to pass both to be installed.
///
/// Android reads only one of the schemes in a file, so every signer in every
/// scheme has to be the expected one.
/// https://source.android.com/docs/security/features/apksigning
public enum AppSourceSignature {
  private static let v2: UInt64 = 0x7109_871a
  private static let v3: UInt64 = 0xf053_68c0
  private static let v31: UInt64 = 0x1b93_ad61
  /// Android 17's hybrid scheme. It has a second, post-quantum signer that no pin
  /// here covers, and Android prefers it to the others.
  private static let v32: UInt64 = 0x70e1_c89f

  /// The most that is read into memory. Android takes nearly 2 GiB, but F-Droid's
  /// own block had 4,096 bytes on 24 December 2026.
  static let maximumBlockBytes: UInt64 = 16 << 20

  private static let damaged = AppSourceError.checkFailed(.damaged)
  private static let unsigned = AppSourceError.checkFailed(.unsigned)

  public static func check(_ file: URL, certificateSHA256: String) throws {
    for certificate in try certificates(in: file) {
      let digest = SHA256.hash(data: Data(certificate))
      guard digest.map({ String(format: "%02x", $0) }).joined() == certificateSHA256 else {
        throw AppSourceError.checkFailed(.otherSigner)
      }
    }
  }

  /// The first certificate of every signer, which is the one Android goes by.
  /// Never empty.
  private static func certificates(in file: URL) throws -> [ArraySlice<UInt8>] {
    var pairs = try signingBlockPairs(file)
    var schemes: [(id: UInt64, value: Fields)] = []
    while !pairs.rest.isEmpty {
      let length = try pairs.number(8)
      var pair = Fields(rest: try pairs.take(length))
      let id = try pair.number(4)
      if id == v32 { throw AppSourceError.checkFailed(.unsupportedScheme) }
      if id == v2 || id == v3 || id == v31 { schemes.append((id, pair)) }
    }
    guard schemes.contains(where: { $0.id == v2 || $0.id == v3 }) else { throw unsigned }

    var certificates: [ArraySlice<UInt8>] = []
    for var scheme in schemes {
      var signers = try scheme.value.prefixed()
      guard !signers.rest.isEmpty else { throw damaged }
      while !signers.rest.isEmpty {
        // v2 and v3 signed data both begin with the digests, then the certificates.
        var signer = try signers.prefixed()
        var signedData = try signer.prefixed()
        _ = try signedData.prefixed()
        var chain = try signedData.prefixed()
        certificates.append(try chain.prefixed().rest)
      }
    }
    return certificates
  }

  /// Reads only the end of central directory record and the signing block, which
  /// sits just before the central directory. The rules for finding them match
  /// Android's, so both read the same bytes.
  private static func signingBlockPairs(_ file: URL) throws -> Fields {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    func read(at offset: UInt64, count: Int) throws -> [UInt8] {
      try handle.seek(toOffset: offset)
      guard let data = try handle.read(upToCount: count), data.count == count else {
        throw damaged
      }
      return [UInt8](data)
    }

    // The record is 22 bytes and a comment of up to 65,535.
    let record = 22
    let tail = Int(min(size, UInt64(record + 0xffff)))
    guard tail >= record else { throw damaged }
    let end = try read(at: size - UInt64(tail), count: tail)
    // Nearest the end first. Its comment has to reach the end of the file exactly.
    let last = tail - record
    let found = stride(from: last, through: 0, by: -1).first { start in
      end[start..<(start + 4)].elementsEqual([0x50, 0x4b, 0x05, 0x06])
        && Int(end[start + 20]) | Int(end[start + 21]) << 8 == last - start
    }
    guard let start = found else { throw damaged }
    let recordOffset = size - UInt64(tail - start)
    // With this ZIP64 locator Android can take the directory's offset from
    // elsewhere and read another block. F-Droid is too small to need ZIP64.
    if recordOffset >= 20 {
      let locator = try read(at: recordOffset - 20, count: 4)
      if locator == [0x50, 0x4b, 0x06, 0x07] { throw damaged }
    }
    var fields = Fields(rest: end[(start + 12)..<(start + 20)])
    let directorySize = try fields.number(4)
    let directoryOffset = try fields.number(4)
    guard directoryOffset + directorySize == recordOffset else { throw damaged }

    // The block is a size, pairs of IDs and values, the size again and a magic.
    let magic = Array("APK Sig Block 42".utf8)
    guard directoryOffset >= 32 else { throw unsigned }
    var footer = Fields(rest: try read(at: directoryOffset - 24, count: 24)[...])
    let blockSize = try footer.number(8)
    guard footer.rest.elementsEqual(magic) else { throw unsigned }
    guard blockSize >= 24, blockSize <= UInt64(Int32.max) - 8, blockSize + 8 <= directoryOffset
    else { throw damaged }
    guard blockSize + 8 <= maximumBlockBytes else {
      throw AppSourceError.checkFailed(.oversizedBlock)
    }
    let block = try read(at: directoryOffset - blockSize - 8, count: Int(blockSize) + 8)
    var header = Fields(rest: block[0..<8])
    guard try header.number(8) == blockSize else { throw damaged }
    return Fields(rest: block[8..<(block.count - 24)])
  }

  /// Little-endian fields, read from the front. Running out means a damaged file.
  private struct Fields {
    var rest: ArraySlice<UInt8>

    mutating func take(_ count: UInt64) throws -> ArraySlice<UInt8> {
      guard count <= UInt64(rest.count) else { throw damaged }
      let field = rest.prefix(Int(count))
      rest = rest.dropFirst(Int(count))
      return field
    }

    mutating func number(_ width: UInt64) throws -> UInt64 {
      try take(width).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// A field that follows its own four-byte length.
    mutating func prefixed() throws -> Fields {
      let length = try number(4)
      return Fields(rest: try take(length))
    }
  }
}
