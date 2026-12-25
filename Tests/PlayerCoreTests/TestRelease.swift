import ImageStore

@testable import PlayerCore

/// Releases for tests, all signed for one key.
enum TestRelease {
  static let key = String(repeating: "87ce", count: 16)

  static func make(_ sequence: Int, patch: String = "2026-12-05") -> InstanceRecord.Release {
    InstanceRecord.Release(
      version: "\(sequence)", sequence: sequence, identity: "images-\(sequence)",
      android: AndroidFacts(
        avbKeySha256: key,
        fingerprint: "emulatte/player/player_arm64:17/TEST/\(sequence):user/release-keys",
        rollbackIndex: 1, securityPatch: .init(system: patch, vendor: patch, boot: patch)))
  }
}
