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
    if release, avbKey != nil, bundled?.avbKey != nil {
      throw PlayerError(
        "This copy of Emulatte only accepts images signed for its built-in key. Click Use Built-in beside Android public key in Runtime. To use your own key, run a development build of Emulatte.")
    }
    guard let key = avbKey ?? bundled?.avbKey else {
      throw PlayerError(
        "The release engine needs an Android public key. Choose one in Runtime, or choose avo-vmm-dev for a development image.")
    }
    return .release(try RuntimeChecks.publicKey(key, bundled: bundled))
  }
}

enum BootMode: Sendable {
  case developer
  case release(Data)

  var state: InstanceBootState {
    switch self {
    case .developer: .developer
    case .release(let key):
      .release(keyDigest: SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined())
    }
  }

  func checkEngine(identity: EngineIdentity?, features: Set<String>) throws {
    switch self {
    case .developer:
      guard identity?.variant != "release", !features.contains("verified-boot") else {
        throw PlayerError("Choose the developer engine named avo-vmm-dev in Runtime.")
      }
    case .release:
      guard identity?.variant != "developer", features.contains("verified-boot") else {
        throw PlayerError("Choose a release engine that supports verified boot, or update Emulatte.")
      }
    }
  }

  func arguments(in runtime: URL) throws -> [String] {
    guard case .release(let key) = self else { return [] }
    // Give the engine the exact bytes we identified, even if the override changes.
    let file = runtime.appending(path: "Emulatte.avbpubkey")
    try key.write(to: file, options: .atomic)
    return ["--avb-key", file.path]
  }
}

/// Android binds the data disk to the boot state and the signing key.
enum InstanceBootState: Codable, Equatable, Sendable {
  case developer
  case release(keyDigest: String)

  private static let name = "BootState.json"
  private static let unreadable = PlayerError(
    "Emulatte can't read this instance's boot settings. Restore its complete folder from a backup.")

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

  func check(in instance: URL) throws {
    if let data = try Self.read(instance.appending(path: Self.name)) {
      guard let saved = try? JSONDecoder().decode(Self.self, from: data) else { throw Self.unreadable }
      try requireMatch(saved)
    }
    if let config = try Self.read(instance.appending(path: "bootconfig.txt")) {
      try requireMatch(Self.engineState(config))
    }
  }

  private func requireMatch(_ saved: Self) throws {
    guard self != saved else { return }
    switch (saved, self) {
    case (.developer, _):
      throw PlayerError("This instance was created with the developer engine. Choose avo-vmm-dev in Runtime to keep using its data.")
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
      try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
  }
}
