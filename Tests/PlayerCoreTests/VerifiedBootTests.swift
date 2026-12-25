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

  @Test func onlyASuccessfulBootBindsAnInstance() async throws {
    try await withTemporaryFolder { folder in
      let release = BootMode.release(key).state
      let other = BootMode.release(Data("other".utf8)).state
      let developer = InstanceBootState.developer
      try release.check(in: folder)
      try other.check(in: folder)
      try developer.check(in: folder)
      try release.save(in: folder)
      try release.check(in: folder)
      #expect(throws: PlayerError.self) { try other.check(in: folder) }
      #expect(throws: PlayerError.self) { try developer.save(in: folder) }
      try release.check(in: folder)
      try Data("broken".utf8).write(to: folder.appending(path: "BootState.json"))
      #expect(throws: PlayerError.self) { try release.check(in: folder) }
    }
    try await withTemporaryFolder { folder in
      try InstanceBootState.developer.save(in: folder)
      #expect(throws: PlayerError.self) { try BootMode.release(key).state.check(in: folder) }
    }
  }

  @Test func anEditedRecordStopsTheStartWithoutNamingAnotherEngine() async throws {
    try await withTemporaryFolder { folder in
      let locked = """
        androidboot.verifiedbootstate="green"
        androidboot.vbmeta.device_state="locked"
        androidboot.vbmeta.public_key_digest="abc"
        """
      let release = InstanceBootState.release(keyDigest: "abc")
      try Data(locked.utf8).write(to: folder.appending(path: "bootconfig.txt"))
      let record = folder.appending(path: "BootState.json")
      for lie in [InstanceBootState.developer, .release(keyDigest: "xyz")] {
        try JSONEncoder().encode(lie).write(to: record)
        for state in [release, lie] {
          let error = #expect(throws: PlayerError.self) { try state.check(in: folder) }
          #expect(error?.message.contains("disagree") == true)
          #expect(error?.message.contains("avo-vmm-dev") == false)
          #expect(error?.damagedInstance == folder)
        }
      }
      try JSONEncoder().encode(release).write(to: record)
      try release.check(in: folder)
      // A true mismatch can also be set aside.
      let error = #expect(throws: PlayerError.self) {
        try InstanceBootState.developer.check(in: folder)
      }
      #expect(error?.damagedInstance == folder)
    }
  }

  @Test func aFullDiskDoesNotStopTheAndroidThatJustStarted() async throws {
    try await withTemporaryFolder { folder in
      let files = FileManager.default
      try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
      defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
      try BootMode.release(key).state.save(in: folder)
      #expect(!files.fileExists(atPath: folder.appending(path: "BootState.json").path))
    }
  }

  @Test func theExistingDiskStateAlsoCountsBeforeTheAppHasARecord() async throws {
    try await withTemporaryFolder { folder in
      let file = folder.appending(path: "bootconfig.txt")
      let unlocked = """
        androidboot.verifiedbootstate="orange"
        androidboot.vbmeta.device_state="unlocked"
        """
      let locked = """
        androidboot.verifiedbootstate = "green"
        androidboot.vbmeta.device_state = "locked"
        androidboot.vbmeta.public_key_digest = "abc"
        """
      let release = InstanceBootState.release(keyDigest: "abc")
      let developer = InstanceBootState.developer
      try Data(unlocked.utf8).write(to: file)
      try developer.check(in: folder)
      #expect(throws: PlayerError.self) { try release.check(in: folder) }
      try Data(locked.utf8).write(to: file)
      try release.check(in: folder)
      #expect(throws: PlayerError.self) { try developer.check(in: folder) }
      #expect(throws: PlayerError.self) {
        try InstanceBootState.release(keyDigest: "xyz").check(in: folder)
      }
      try Data().write(to: file)
      #expect(throws: PlayerError.self) { try developer.check(in: folder) }
    }
  }
}
