import CryptoKit
import Foundation
import Testing

@testable import ImageStore

@Suite("Installed record")
struct RecordTests {
  @Test func forgedRecordCannotStopUpdates() async throws {
    let fixture = try Fixture()
    let first = try fixture.make()
    _ = try await fixture.store(first).install(from: base)
    let next = fixture.store(try fixture.make(2))
    let url = next.images.appending(path: "installed.json")

    let highest = try #require(fixture.renumber(first, to: 1 << 53).files["manifest.json"])
    let other = P256.Signing.PrivateKey()
    let sign: (Data) throws -> P256.Signing.ECDSASignature = other.signature(for:)
    let unsigned = ImageRelease(
      version: "\u{202e}1", sequence: .max, identity: "x", hashes: [:],
      android: AndroidFacts(
        avbKeySha256: "x", fingerprint: "x", rollbackIndex: 1,
        securityPatch: .init(system: "x", vendor: "x", boot: "x")),
      minimumReplaceableSequence: 1)
    for record in [
      try JSONEncoder().encode(unsigned),
      try JSONEncoder().encode(
        InstalledRecord(manifest: highest, signature: sign(highest).derRepresentation)),
    ] {
      try record.write(to: url)
      #expect(throws: ImageStoreError.untrustedRecord) { try next.installed() }
      #expect(try await next.release(at: base).sequence == 2)
    }
    _ = try await next.install(from: base)
    try fixture.check(next, sequence: 2)
  }

  @Test func damagedRecordIsRepairedWithoutADownload() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let store = fixture.store(server)
    let release = try await store.install(from: base)
    let requests = await server.requests.chunks.count
    let url = store.images.appending(path: "installed.json")
    let outside = fixture.root.appending(path: "outside.json")
    try FileManager.default.copyItem(at: url, to: outside)
    for bytes in [Data(), Data("{".utf8), Data(count: Storage.maxRecord + 1), nil] as [Data?] {
      try FileManager.default.removeItem(at: url)
      if let bytes {
        try bytes.write(to: url)
      } else {
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
      }
      #expect(throws: ImageStoreError.untrustedRecord) { try store.installed() }
      #expect(try await store.install(from: base) == release)
      try fixture.check(store, sequence: 1)
    }
    #expect(await server.requests.chunks.count == requests)
  }

  @Test func recordNeedsAPinnedKeyButNoAppVersion() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let release = try await fixture.store(server).install(from: base)
    let older = ImageStore(
      root: fixture.storeRoot, keys: [fixture.key.publicKey], appVersion: "1.0", transport: server)
    #expect(try older.installed() == release)
    let rotated = ImageStore(
      root: fixture.storeRoot, keys: [P256.Signing.PrivateKey().publicKey], appVersion: "1.2",
      transport: server)
    #expect(throws: ImageStoreError.untrustedRecord) { try rotated.installed() }
  }
}
