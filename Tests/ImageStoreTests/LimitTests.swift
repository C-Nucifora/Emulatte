import CryptoKit
import Foundation
import Testing

@testable import ImageStore

@Suite("Package bounds")
struct LimitTests {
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
}
