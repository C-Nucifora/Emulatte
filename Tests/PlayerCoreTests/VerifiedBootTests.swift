import EngineClient
import Foundation
import Testing

@testable import PlayerCore

@Suite("Verified boot")
struct VerifiedBootTests {
  private let key = Data("public key".utf8)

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
