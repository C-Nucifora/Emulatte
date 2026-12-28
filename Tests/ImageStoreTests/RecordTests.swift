import CryptoKit
import Foundation
import Testing

@testable import ImageStore

@Suite("Installed record")
struct RecordTests {
  @Test func onlyTheCompleteSelectedReleaseCanReachTheEngine() async throws {
    let fixture = try Fixture()
    let store = fixture.store(try fixture.make())
    let release = try await store.install(from: base)
    let images = store.images
    try FileManager.default.removeItem(at: images.appending(path: "userdata.img"))
    try store.withInstalledImages(for: release) { folder -> Void in
      #expect(folder == images)
      // Another installer cannot replace the package until the engine is done.
      #expect(throws: ImageStoreError.busy) {
        try store.withInstalledImages(for: release) { _ in Issue.record("Acquired the lock twice") }
      }
    }
    let superImage = images.appending(path: "super.img")
    var bytes = try Data(contentsOf: superImage)
    bytes[0] ^= 1
    try bytes.write(to: superImage)
    for missing in [false, true] {
      if missing { try FileManager.default.removeItem(at: superImage) }
      #expect(try store.installed() == release)
      #expect(throws: ImageStoreError.imageMismatch("super.img")) {
        try store.withInstalledImages(for: release) { _ in Issue.record("Used incomplete images") }
      }
    }
    let replacement = fixture.store(try fixture.make(2))
    let second = try await replacement.install(from: base)
    #expect(throws: ImageStoreError.releaseChanged) {
      try store.withInstalledImages(for: release) { _ in Issue.record("Used a different release") }
    }
    #expect(try store.withInstalledImages(for: second) { $0 } == images)
  }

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
      Data(repeating: 91, count: 513), Data(String(repeating: #"{"a":"#, count: 513).utf8),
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

  @Test func repairingTheRecordReusesImagesWhenCloningWorks() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let store = fixture.store(server)
    let release = try await store.install(from: base)
    let requests = await server.requests.chunks.count
    let repair = try fixture.canCloneImages() ? 0 : requests
    var expected = requests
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
      expected += repair
      #expect(await server.requests.chunks.count == expected)
      try fixture.check(store, sequence: 1)
    }
  }

  @Test func anOlderAppCanIdentifyInstalledImagesButCannotUseThem() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let store = fixture.store(server)
    let release = try await store.install(from: base)
    let older = ImageStore(
      root: fixture.storeRoot, keys: [fixture.key.publicKey], appVersion: "1.0", transport: server)
    #expect(try older.installed() == release)
    #expect(throws: ImageStoreError.updateRequired("1.2")) {
      try older.installed(verifyingSystemImages: true)
    }
    #expect(throws: ImageStoreError.updateRequired("1.2")) {
      try older.withInstalledImages(for: release) { _ in Issue.record("Used incompatible images") }
    }
    #expect(try store.withInstalledImages(for: release) { $0 } == store.images)

    // An untrusted record cannot tell even an older app to update.
    let rotated = ImageStore(
      root: fixture.storeRoot, keys: [P256.Signing.PrivateKey().publicKey], appVersion: "1.0",
      transport: server)
    #expect(throws: ImageStoreError.untrustedRecord) { try rotated.installed() }
    #expect(throws: ImageStoreError.untrustedRecord) {
      try rotated.installed(verifyingSystemImages: true)
    }
  }
}
