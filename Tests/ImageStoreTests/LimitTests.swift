import CryptoKit
import Darwin
import Foundation
import Testing

@testable import ImageStore

@Suite("Package bounds")
struct LimitTests {
  #if compiler(>=6.2)
    @Test func imageReadsReleaseTheirBuffers() async throws {
      // Isolate the heap counters from tests that install other packages at the same time.
      let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
        let fixture = try Fixture()
        let server = try fixture.make()
        // The fixture's largest chunk is a MiB of random bytes, almost as large compressed.
        guard let data = server.files.values.max(by: { $0.count < $1.count }) else {
          throw ImageStoreError.damagedChunk
        }
        let path = fixture.root.appending(path: "sample.xz")
        try data.write(to: path)
        let file = try FileHandle(forReadingFrom: path)
        defer { try? file.close() }
        let digest = SHA256.hash(data: data).hex
        func allocated() -> Int {
          var stats = malloc_statistics_t()
          malloc_zone_statistics(nil, &stats)
          return stats.size_in_use
        }
        // A single worker can read many files before draining its outer pool.
        try autoreleasepool {
          let before = allocated()
          for _ in 0..<24 {
            guard try matches(file, size: data.count, digest: digest) else {
              throw ImageStoreError.damagedChunk
            }
            try XZ.decode(file, size: 1 << 20) { _ in }
          }
          print("retained", allocated() - before)
        }
      }
      let output = String(decoding: result.standardOutputContent, as: UTF8.self)
      let line = try #require(output.split(separator: "\n").last { $0.hasPrefix("retained ") })
      let added = try #require(Int(line.dropFirst("retained ".count)))
      // Retaining even one of the two passes would add about 24 MiB.
      #expect(added < 12 << 20)
    }
  #endif

  @Test func envelope() async throws {
    let fixture = try Fixture()
    for (name, limit) in [("manifest.json", 16 << 20), ("manifest.json.sig", 1024)] {
      var files = ["manifest.json": Data()]
      files[name] = Data(count: limit + 1)
      let store = fixture.store(Server(files: files))
      await #expect(throws: ImageStoreError.tooLarge) { try await store.release(at: base) }
    }
  }

  @Test func signedFields() throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    typealias Object = [String: Any]
    let json = try #require(
      try JSONSerialization.jsonObject(with: server.files["manifest.json"]!) as? Object)
    func rejectsBytes(_ data: Data) throws {
      let signature = try fixture.signature(data)
      #expect(throws: ImageStoreError.badManifest) {
        try Manifest(bytes: data, signature: signature, keys: [fixture.key.publicKey], appVersion: "1.2")
      }
    }
    func rejects(_ change: (inout Object) -> Void) throws {
      var object = json
      change(&object)
      try rejectsBytes(JSONSerialization.data(withJSONObject: object))
    }
    let text = String(decoding: server.files["manifest.json"]!, as: UTF8.self)
    try rejectsBytes(Data(text.replacingOccurrences(of: "\n}", with: ",\n}").utf8))
    try rejectsBytes(Data(text.replacingOccurrences(of: "\"sequence\": 1", with: "\"sequence\": 1.0").utf8))
    try rejectsBytes(Data([0xef, 0xbb, 0xbf] as [UInt8]) + Data(text.utf8))
    for (field, repeated) in [
      ("\"sequence\": 1", "\"sequence\": 1, \"sequence\": 2"),
      ("\"sequence\": 1", "\"s\\u0065quence\": 2, \"sequence\": 1"),
      ("\"zero\": true", "\"zero\": true, \"zero\": true"),
    ] {
      let changed = text.replacingOccurrences(of: field, with: repeated)
      #expect(changed != text)
      try rejectsBytes(Data(changed.utf8))
    }
    for (key, value) in [
      ("format", 2), ("version", ""), ("version", String(repeating: "v", count: 65)),
      ("kind", "other"), ("architecture", "x86"), ("compression", "lzma"),
      ("chunkSize", 0), ("chunkSize", (256 << 20) + 1), ("sequence", true), ("sequence", 0),
      ("sequence", (1 << 53) + 1), ("minimumAppVersion", "1..2"), ("identity", "abc"),
    ] as [(String, Any)] {
      try rejects { $0[key] = value }
    }
    try rejects { $0["minimumReplaceableSequence"] = 2 }
    try rejects { $0["minimumReplaceableSequence"] = nil }
    try rejects { $0["android"] = nil }
    let android = try #require(json["android"] as? Object)
    let patch = try #require(android["securityPatch"] as? Object)
    let long = String(repeating: "1", count: 255)
    for (key, value) in [
      ("avbKeySha256", "ABC"), ("rollbackIndex", 0), ("rollbackIndex", "1000"), ("securityPatch", "2026-12-05"),
      ("fingerprint", "a/b/c:17/T/1:user/release keys"), ("fingerprint", "a/b/c:17/T/\(long):user/k"),
      ("fingerprint", "a/b/c:17/T:user/k"), ("fingerprint", "a//c:17/T/1:user/k"),
      ("fingerprint", "a/b/c:17/T/1:user/k:x"),
    ] as [(String, Any)] {
      var changed = android
      changed[key] = value
      try rejects { $0["android"] = changed }
    }
    for (key, value) in [("system", "2026-13-05"), ("vendor", ""), ("boot", "2026-12-05\n")] {
      var dates = patch
      dates[key] = value
      var changed = android
      changed["securityPatch"] = dates
      try rejects { $0["android"] = changed }
    }
    let files = try #require(json["files"] as? [Object])
    try rejects { $0["files"] = Array(files.dropFirst()) }
    let chunks = try #require(files[0]["chunks"] as? [Object])
    for (key, value) in [
      ("size", (1 << 40) + 1), ("size", 0), ("name", "../boot.img"),
      ("sha256", "bad"), ("chunks", [] as [Object]), ("chunks", chunks + chunks),
    ] as [(String, Any)] {
      var changed = files
      changed[0][key] = value
      try rejects { $0["files"] = changed }
    }
    let size = try #require(chunks[0]["size"] as? Int)
    for (key, value) in [
      ("zero", false), ("zero", 1), ("size", size + 1), ("size", size - 1),
      ("compressedSha256", String(repeating: "A", count: 64)), ("compressedSize", 0),
      ("compressedSize", size + size / 64 + 4097),
    ] as [(String, Any)] {
      var changed = chunks
      changed[0][key] = value
      var entries = files
      entries[0]["chunks"] = changed
      try rejects { $0["files"] = entries }
    }
  }

  @Test func xzBounds() throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let bytes = try #require(server.files[server.firstChunk])
    let source = fixture.root.appending(path: "source-1/boot.img")
    let size = try Data(contentsOf: source).count
    func decode(_ data: Data, as expected: Int) throws {
      let path = fixture.root.appending(path: "test.xz")
      try data.write(to: path)
      let file = try FileHandle(forReadingFrom: path)
      defer { try? file.close() }
      try XZ.decode(file, size: expected) { _ in }
    }
    #expect(throws: ImageStoreError.invalidXZ) { try decode(bytes, as: size - 1) }
    #expect(throws: ImageStoreError.invalidXZ) { try decode(bytes, as: size + 1) }
    #expect(throws: ImageStoreError.invalidXZ) { try decode(bytes.dropLast(), as: size) }
    #expect(throws: ImageStoreError.invalidXZ) { try decode(bytes + bytes, as: size) }
    var damaged = bytes
    // A single-block stream with two one-byte index sizes has an 8-byte index.
    damaged[damaged.count - 21] ^= 1
    #expect(throws: ImageStoreError.invalidXZ) { try decode(damaged, as: size) }
    var memory = bytes
    // The maker emits one LZMA2 filter. Property 30 asks for a 128 MiB dictionary.
    #expect(memory[16] == 22)
    memory[16] = 30
    #expect(throws: ImageStoreError.decoderMemory) { try decode(memory, as: size) }
  }

  @Test func signatureForms() throws {
    let fixture = try Fixture()
    let bytes = try #require(try fixture.make().files["manifest.json"])
    let signature = try fixture.signature(bytes)
    func parse(_ signature: Data) throws {
      _ = try Manifest(
        bytes: bytes, signature: signature, keys: [fixture.key.publicKey], appVersion: "1.2")
    }
    try parse(signature)
    let raw = try P256.Signing.ECDSASignature(derRepresentation: signature).rawRepresentation
    let longLength: Data = Data([0x30, 0x81] as [UInt8]) + signature.dropFirst()
    let zeros: [UInt8] = [0x30, 6, 2, 1, 0, 2, 1, 0]
    let otherCurve = try P384.Signing.PrivateKey().signature(for: bytes).derRepresentation
    let refused: [Data] = [
      Data(), raw, signature + Data([0]), signature.dropLast(), longLength, Data(zeros), otherCurve,
    ]
    for form in refused {
      #expect(throws: ImageStoreError.badSignature) { try parse(form) }
    }
    #expect(throws: ImageStoreError.badSignature) {
      try Manifest(bytes: bytes, signature: signature, keys: [], appVersion: "1.2")
    }
  }

  /// Every block has its own dictionary size, so the first header is not enough.
  @Test func laterXZBlocks() throws {
    let fixture = try Fixture()
    try fixture.run(["python3", "-B", "-c", Self.twoBlocks])
    func decode(_ data: Data) throws -> Data {
      let path = fixture.root.appending(path: "test.xz")
      try data.write(to: path)
      let file = try FileHandle(forReadingFrom: path)
      defer { try? file.close() }
      var output = Data()
      try XZ.decode(file, size: 2) { output.append($0) }
      return output
    }
    func load(_ bits: Int) throws -> Data {
      try Data(contentsOf: fixture.root.appending(path: "\(bits).xz"))
    }
    let good = try load(22)
    #expect(try decode(good) == Data("ab".utf8))
    #expect(try decode(load(29)) == Data("ab".utf8))
    for bits in [30, 40] {
      #expect(throws: ImageStoreError.decoderMemory) { try decode(load(bits)) }
    }
    #expect(throws: ImageStoreError.invalidXZ) { try decode(good + Data(count: 4)) }
    for count in 0..<good.count {
      #expect(throws: ImageStoreError.invalidXZ) { try decode(good.prefix(count)) }
    }
    for bit in 0..<good.count * 8 {
      var damaged = good
      damaged[bit / 8] ^= 1 << (bit % 8)
      #expect(throws: ImageStoreError.self) { try decode(damaged) }
    }
  }

  private static let twoBlocks = """
    import lzma, struct, sys, zlib
    def number(n):
        out = b""
        while n > 127:
            out, n = out + bytes([n & 127 | 128]), n >> 7
        return out + bytes([n])
    def crc(data): return data + struct.pack("<I", zlib.crc32(data))
    def pad(data): return data + bytes(-len(data) % 4)
    def stream(blocks):
        body, index = b"", b"\\0" + number(len(blocks))
        for bits, raw in blocks:
            packed = lzma.compress(raw, lzma.FORMAT_RAW, filters=[{"id": lzma.FILTER_LZMA2, "dict_size": 1 << 16}])
            header = crc(b"\\x02\\0\\x21\\x01" + bytes([bits]) + bytes(3))
            body += pad(header + packed) + struct.pack("<I", zlib.crc32(raw))
            index += number(len(header) + len(packed) + 4) + number(len(raw))
        index = crc(pad(index))
        footer = struct.pack("<I", len(index) // 4 - 1) + b"\\0\\x01"
        return b"\\xfd7zXZ\\0" + crc(b"\\0\\x01") + body + index + struct.pack("<I", zlib.crc32(footer)) + footer + b"YZ"
    for bits in (22, 29, 30, 40):
        open("%d.xz" % bits, "wb").write(stream([(22, b"a"), (bits, b"b")]))
    """
}
