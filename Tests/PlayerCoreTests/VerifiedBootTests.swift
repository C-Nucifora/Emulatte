import CryptoKit
import EngineClient
import Foundation
import Testing

@testable import PlayerCore

@Suite("Verified boot")
struct VerifiedBootTests {
  private let key = Data("public key".utf8)

  @Test func theBundledKeyHasTheDigestThatPackagesName() async throws {
    try await withTemporaryFolder { app in
      for folder in ["Contents/Resources/Renderer", "Contents/Helpers"] {
        try FileManager.default.createDirectory(
          at: app.appending(path: folder), withIntermediateDirectories: true)
      }
      try Data().write(to: app.appending(path: "Contents/Helpers/avo-vmm"))
      let bundled = try #require(BundledRuntime(app: app))
      #expect(bundled.avbKeyDigest == nil)
      let file = app.appending(path: "Contents/Resources/Emulatte.avbpubkey")
      try key.write(to: file)
      let digest = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
      #expect(bundled.avbKeyDigest == digest)
      // A key that can't be read must not look like a build without one.
      try Data().write(to: file)
      #expect(bundled.avbKeyDigest == "")
    }
  }

  @Test func onlyReleaseTakesTheKeyAndRequiresTheFeature() async throws {
    try await withTemporaryFolder { folder in
      let release = BootMode.release(key)
      let developer = BootMode.developer
      let standard = try #require(EngineIdentity(line: "avo-vmm 0.1.0 release"))
      let dev = try #require(EngineIdentity(line: "avo-vmm 0.1.0 developer"))
      try developer.checkEngine(identity: dev, features: [])
      try release.checkEngine(identity: standard, features: ["verified-boot"])
      #expect(throws: PlayerError.self) { try release.checkEngine(identity: standard, features: []) }
      #expect(throws: PlayerError.self) {
        try release.checkEngine(identity: dev, features: ["verified-boot"])
      }
      #expect(throws: PlayerError.self) { try developer.checkEngine(identity: standard, features: []) }
      #expect(throws: PlayerError.self) {
        try developer.checkEngine(identity: nil, features: ["verified-boot"])
      }
      #expect(try developer.arguments(in: folder).isEmpty)
      let file = folder.appending(path: "Emulatte.avbpubkey")
      #expect(try release.arguments(in: folder) == ["--avb-key", file.path])
      #expect(try Data(contentsOf: file) == key)
      let limited = BootMode.release(key, minimumRollback: 1_796_428_801)
      #expect(
        try limited.arguments(in: folder) == ["--avb-key", file.path, "--avb-min-rollback", "1796428801"])
      try limited.checkEngine(identity: standard, features: ["verified-boot", "min-rollback"])
      #expect(throws: PlayerError.self) {
        try limited.checkEngine(identity: standard, features: ["verified-boot"])
      }
      // Raising the limit must not make an instance look foreign.
      #expect(limited.state == release.state)
    }
  }

  @Test func theModeSaysWhatTheEngineReportsForItsInstances() async throws {
    let digest = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
    let release = BootMode.release(key).state
    #expect(release == .green(key: digest))
    #expect(BootMode.developer.state == .orange)
    // The engine keeps an instance's boot state in its manifest and reports it.
    // A start with another one is refused before Android can erase anything.
    let other = BootMode.release(Data("other".utf8)).state
    #expect(InstanceText.otherBoot(made: release, now: release, canChooseKey: false) == nil)
    #expect(InstanceText.otherBoot(made: other, now: release, canChooseKey: false) != nil)
    #expect(InstanceText.otherBoot(made: .orange, now: release, canChooseKey: false) != nil)
    #expect(InstanceText.otherBoot(made: release, now: .orange, canChooseKey: true) != nil)
    try await withTemporaryFolder { folder in
      #expect(try BootMode.developer.keyFile(in: folder) == nil)
      let file = try #require(try BootMode.release(key).keyFile(in: folder))
      #expect(try Data(contentsOf: file) == key)
    }
  }
}
