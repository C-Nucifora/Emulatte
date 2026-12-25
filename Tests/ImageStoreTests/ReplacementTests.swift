import CryptoKit
import Foundation
import Testing

@testable import ImageStore

@Suite("Replacing a release")
struct ReplacementTests {
  private func release(
    _ sequence: Int, images: String? = nil, key: String = "key", from lowest: Int = 1, index: Int? = nil,
    patch: String = "2026-12-05", fingerprint: String? = nil
  ) -> ImageRelease {
    ImageRelease(
      version: "\(sequence)", sequence: sequence, identity: images ?? "images \(sequence)", hashes: [:],
      android: AndroidFacts(
        avbKeySha256: key, fingerprint: fingerprint ?? "build \(sequence)", rollbackIndex: index ?? sequence,
        securityPatch: .init(system: "2026-12-05", vendor: patch, boot: "2026-12-05")),
      minimumReplaceableSequence: lowest)
  }

  @Test func onlyANewerReleaseInTheSameChainReplacesInPlace() {
    let old = release(5)
    func result(_ new: ImageRelease, engine: Bool = true) -> ImageReplacement {
      new.replacement(of: old, engineUpdatesInPlace: engine)
    }
    #expect(result(release(6)) == .inPlace)
    #expect(result(release(6, from: 5)) == .inPlace)
    #expect(result(release(6, from: 6)) == .newInstance(.tooFar))
    #expect(result(release(6), engine: false) == .newInstance(.engine))
    #expect(result(release(4)) == .newInstance(.notNewer))
    #expect(result(release(5, images: "others")) == .newInstance(.notNewer))
    #expect(result(old) == .same)
    #expect(result(release(6, images: old.identity)) == .same)
  }

  @Test func anotherKeyIsNeverAnUpdate() {
    let old = release(5)
    for new in [release(6, key: "new"), release(6, images: old.identity, key: "new")] {
      #expect(new.replacement(of: old, engineUpdatesInPlace: true) == .newInstance(.otherKey))
    }
  }

  @Test func factsThatContradictTheRangeStopAnUpdate() {
    let old = release(5)
    for new in [
      release(6, index: 4), release(6, patch: "2026-11-05"), release(6, fingerprint: "build 5"),
    ] {
      #expect(new.replacement(of: old, engineUpdatesInPlace: true) == .newInstance(.contradiction))
    }
    #expect(release(6, index: 5).replacement(of: old, engineUpdatesInPlace: true) == .inPlace)
  }

  @Test func theKeyAndTheMinimumStopBeforeAnyChunk() async throws {
    let fixture = try Fixture()
    let server = try fixture.make(2)
    func store(key: String?, minimum: Int) -> ImageStore {
      ImageStore(
        root: fixture.storeRoot, keys: [fixture.key.publicKey], appVersion: "1.2", androidKey: key,
        minimumSequence: minimum, transport: server)
    }
    let facts = try await store(key: nil, minimum: 1).release(at: base).android
    #expect(facts.rollbackIndex == 1002)
    #expect(facts.securityPatch.boot == "2026-11-05")
    #expect(facts.fingerprint.hasSuffix(":17/TEST/1002:user/release-keys"))
    for allow in [false, true] {
      await #expect(throws: ImageStoreError.otherAndroidKey) {
        try await store(key: "another", minimum: 1).install(from: base, allowDowngrade: allow)
      }
      // The user can't ask for less than the app takes.
      await #expect(throws: ImageStoreError.belowMinimum(3)) {
        try await store(key: facts.avbKeySha256, minimum: 3).install(from: base, allowDowngrade: allow)
      }
    }
    #expect(await server.requests.chunks.isEmpty)
    let installed = try await store(key: facts.avbKeySha256, minimum: 2).install(from: base)
    #expect(installed.android == facts)
    #expect(try store(key: nil, minimum: 1).installed() == installed)
  }
}
