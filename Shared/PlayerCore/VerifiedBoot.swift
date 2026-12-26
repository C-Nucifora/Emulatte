import EngineClient
import Foundation

#if canImport(Darwin)
import CryptoKit
import Darwin

extension RuntimeConfiguration {
  /// The chosen engine runs, or none. Another file beside it never takes its place.
  public func engine(with bundled: BundledRuntime?) -> URL? { executable ?? bundled?.defaultEngine }

  /// The team's signature isn't enough for these. An engine from an old release has
  /// it too, with every fault fixed since, and the renderer folder has a file that
  /// nobody signs, which names the library to load.
  func refuseReplacements(of bundled: BundledRuntime) throws {
    let page = RuntimeLabels.packaged
    if renderer != nil {
      throw PlayerError(
        "Emulatte needs its own graphics software. \(page.restore(page.graphics))")
    }
    // `bootMode` has more to say about the developer engine.
    if let executable, executable.lastPathComponent != Self.developerEngineName,
      executable.standardizedFileURL.path != bundled.engine.standardizedFileURL.path
    {
      throw PlayerError(
        "Emulatte needs its own software to run Android. \(page.restore(page.support))")
    }
  }

  /// Any program of this Mac user can edit the saved settings. A Developer ID build
  /// has the user's camera and microphone access, so they can't turn off its image
  /// checks or replace the key it carries.
  func bootMode(engine: URL, bundled: BundledRuntime?, signing: any SignatureChecking) throws
    -> BootMode
  {
    let release = try signing.appTeam() != nil
    let page = RuntimeLabels.packaged
    if engine.lastPathComponent == Self.developerEngineName {
      guard !release else {
        guard executable != nil else { throw PlayerError(RuntimeLabels.incomplete) }
        throw PlayerError(
          "Emulatte can’t verify Android with the selected software. \(page.restore(page.support))")
      }
      return .developer
    }
    if release, bundled?.avbKey == nil {
      throw PlayerError(RuntimeLabels.cannotVerify)
    }
    if release, avbKey != nil {
      throw PlayerError(
        "Emulatte needs its own key to verify Android. \(page.restore(page.verification))")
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

  /// A signed copy accepts only the built-in key, so it
  /// must never tell anyone to choose one.
  func canChooseKey(bundled: BundledRuntime?, signing: any SignatureChecking) -> Bool {
    signing.isDevelopmentBuild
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
#endif

enum BootMode: Sendable {
  case developer
  case release(Data, minimumRollback: Int? = nil)

  #if canImport(Darwin)
  /// What the engine will say about an instance that this mode makes. Android
  /// binds the data disk to it, and the engine keeps it in its manifest.
  var state: InstanceState.Boot {
    switch self {
    case .developer: .orange
    case .release(let key, _): .green(key: Self.digest(of: key))
    }
  }

  static func digest(of key: Data) -> String {
    SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
  }
  #endif

  func checkEngine(identity: EngineIdentity?, features: Set<String>) throws {
    switch self {
    case .developer:
      guard identity?.variant != "release", !features.contains("verified-boot") else {
        throw PlayerError("Choose the developer engine named avo-vmm-dev in Runtime.")
      }
    case .release(_, let minimum):
      guard identity?.variant != "developer", features.contains("verified-boot") else {
        throw PlayerError("This copy of Emulatte can’t verify Android at startup. Update or reinstall Emulatte.")
      }
      // Leaving the limit out would start images that this app must refuse.
      guard minimum == nil || features.contains("min-rollback") else {
        throw PlayerError("Emulatte can’t check whether this Android version is too old. Update or reinstall Emulatte.")
      }
    }
  }

  /// Writes the key into a private folder and returns its place. Nil for the
  /// developer engine, which takes no key.
  func keyFile(in folder: URL) throws -> URL? {
    guard case .release(let key, _) = self else { return nil }
    // Give the engine the exact bytes we identified, even if the override changes.
    let file = folder.appending(path: "Emulatte.avbpubkey")
    try key.write(to: file, options: .atomic)
    return file
  }

  var minimumRollback: Int? {
    guard case .release(_, let minimum) = self else { return nil }
    return minimum
  }

  static func arguments(key: URL, minimumRollback: Int?) -> [String] {
    ["--avb-key", key.path] + (minimumRollback.map { ["--avb-min-rollback", String($0)] } ?? [])
  }

  func arguments(in runtime: URL) throws -> [String] {
    try keyFile(in: runtime).map { Self.arguments(key: $0, minimumRollback: minimumRollback) } ?? []
  }
}
