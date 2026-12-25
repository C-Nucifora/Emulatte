import CryptoKit
import Darwin
import EngineClient
import Foundation

extension RuntimeConfiguration {
  /// The chosen engine runs, or none. Another file beside it never takes its place.
  public func engine(with bundled: BundledRuntime?) -> URL? { executable ?? bundled?.defaultEngine }

  /// Any program of this Mac user can edit the saved settings. A Developer ID build
  /// has the user's camera and microphone access, so they can't turn off its image
  /// checks or replace the key it carries.
  func bootMode(engine: URL, bundled: BundledRuntime?, signing: any SignatureChecking) throws
    -> BootMode
  {
    let release = try signing.appTeam() != nil
    if engine.lastPathComponent == Self.developerEngineName {
      guard !release else {
        throw PlayerError(
          "This copy of Emulatte only starts verified images, and avo-vmm-dev doesn't check them. Use the built-in engine. For a development image, run a development build of Emulatte.")
      }
      return .developer
    }
    if release, bundled?.avbKey == nil {
      throw PlayerError(
        "This copy of Emulatte has no Android public key of its own, so it can't check images. Reinstall Emulatte.")
    }
    if release, avbKey != nil {
      throw PlayerError(
        "This copy of Emulatte only accepts images signed for its built-in key. Click Use Built-in beside Android public key in Runtime. To use your own key, run a development build of Emulatte.")
    }
    guard let key = avbKey ?? bundled?.avbKey else {
      throw PlayerError(
        "The release engine needs an Android public key. Choose one in Runtime, or choose avo-vmm-dev for a development image.")
    }
    // The limit belongs to the built-in key. Another key has its own releases.
    let floors = avbKey == nil ? try bundled?.floors(isRelease: release) : nil
    return .release(
      try RuntimeChecks.publicKey(key, bundled: bundled), minimumRollback: floors?.rollbackIndex)
  }
}

extension BundledRuntime {
  /// The SHA-256 of the key in the app, or nil in a build that carries none.
  /// Empty if the key can't be read, which matches no image package.
  var avbKeyDigest: String? {
    avbKey.map { key in
      (try? RuntimeChecks.publicKey(key, bundled: self)).map(BootMode.digest(of:)) ?? ""
    }
  }
}

enum BootMode: Sendable {
  case developer
  case release(Data, minimumRollback: Int? = nil)

  var state: InstanceBootState {
    switch self {
    case .developer: .developer
    case .release(let key, _):
      .release(keyDigest: Self.digest(of: key))
    }
  }

  static func digest(of key: Data) -> String {
    SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
  }

  func checkEngine(identity: EngineIdentity?, features: Set<String>) throws {
    switch self {
    case .developer:
      guard identity?.variant != "release", !features.contains("verified-boot") else {
        throw PlayerError("Choose the developer engine named avo-vmm-dev in Runtime.")
      }
    case .release(_, let minimum):
      guard identity?.variant != "developer", features.contains("verified-boot") else {
        throw PlayerError("Choose a release engine that supports verified boot, or update Emulatte.")
      }
      // Leaving the limit out would start images that this app must refuse.
      guard minimum == nil || features.contains("min-rollback") else {
        throw PlayerError("This engine can't refuse Android images that are too old. Use the built-in engine, or update Emulatte.")
      }
    }
  }

  func arguments(in runtime: URL) throws -> [String] {
    guard case .release(let key, let minimum) = self else { return [] }
    // Give the engine the exact bytes we identified, even if the override changes.
    let file = runtime.appending(path: "Emulatte.avbpubkey")
    try key.write(to: file, options: .atomic)
    return ["--avb-key", file.path] + (minimum.map { ["--avb-min-rollback", String($0)] } ?? [])
  }
}

/// Android binds the data disk to the boot state and the signing key.
enum InstanceBootState: Codable, Equatable, Sendable {
  case developer
  case release(keyDigest: String)

  private static let name = "BootState.json"
  private static let unreadable = PlayerError(
    "Emulatte can't read this instance's boot settings. Restore its complete folder from a backup.")
  private static let conflicting = PlayerError(
    "This instance has two records of its boot settings, and they disagree. Restore its complete folder from a backup.")

  private static func read(_ file: URL) throws -> Data? {
    var info = stat()
    if lstat(file.path, &info) != 0 {
      if errno == ENOENT { return nil }
      throw unreadable
    }
    guard info.st_mode & S_IFMT == S_IFREG, let data = try? Data(contentsOf: file)
    else { throw unreadable }
    return data
  }

  /// Also covers instances made before the app saved a record, or interrupted
  /// after the engine wrote bootconfig.txt but before Android answered.
  private static func engineState(_ data: Data) throws -> Self {
    guard let text = String(data: data, encoding: .utf8) else { throw unreadable }
    var fields: [String: String] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
      let pair = line.split(separator: "=", maxSplits: 1).map {
        $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
      }
      if pair.count == 2 { fields[pair[0]] = pair[1] }
    }
    switch (fields["androidboot.verifiedbootstate"], fields["androidboot.vbmeta.device_state"]) {
    case ("orange", "unlocked"): return .developer
    case ("green", "locked"):
      guard let digest = fields["androidboot.vbmeta.public_key_digest"], !digest.isEmpty
      else { throw unreadable }
      return .release(keyDigest: digest)
    default: throw unreadable
    }
  }

  /// Any program of this Mac user can edit both records. Android may format a data
  /// disk that starts in another state, so either one can refuse a start. Neither
  /// can start one the engine would refuse. It checks bootconfig.txt again.
  func check(in instance: URL) throws {
    do {
      var saved: Self?
      if let data = try Self.read(instance.appending(path: Self.name)) {
        guard let state = try? JSONDecoder().decode(Self.self, from: data) else {
          throw Self.unreadable
        }
        saved = state
      }
      if let config = try Self.read(instance.appending(path: "bootconfig.txt")) {
        let state = try Self.engineState(config)
        // Don't send anyone to another engine on the word of one edited file.
        guard saved == nil || saved == state else { throw Self.conflicting }
        saved = state
      }
      if let saved { try requireMatch(saved) }
    } catch let error as PlayerError {
      // The Runtime page then offers to set the instance aside.
      throw PlayerError(error.message, damagedInstance: instance)
    }
  }

  private func requireMatch(_ saved: Self) throws {
    guard self != saved else { return }
    switch (saved, self) {
    case (.developer, _):
      throw PlayerError("This instance ran without image verification, so the release engine can't open its data. Only the developer engine in a development build of Emulatte can.")
    case (.release, .developer):
      throw PlayerError("This instance needs the release engine. Choose avo-vmm and the original Android public key in Runtime.")
    case (.release, .release):
      throw PlayerError("This instance was created with a different Android public key. Choose the original key in Runtime.")
    }
  }

  func save(in instance: URL) throws {
    let file = instance.appending(path: Self.name)
    try check(in: instance)
    if !FileManager.default.fileExists(atPath: file.path) {
      // bootconfig.txt has the same facts. A full disk must not stop a running Android.
      try? JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
  }
}
