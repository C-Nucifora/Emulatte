import CryptoKit
import Foundation
import ImageStore

public struct ImageSource: Sendable {
  let base: URL
  let keys: [P256.Signing.PublicKey]
  let appVersion: String
  let support: URL
  let transport: any ImageTransport
  /// A signed app that lacks them takes no images.
  let floors: Result<ReleaseFloors?, any Error>
  /// The SHA-256 of the Android public key that images must be signed for. Nil
  /// checks nothing. Empty accepts no images.
  let androidKey: String?
  let root: URL
  /// The address and key came from the environment, not from the signed app.
  let testing: Bool

  private static let folder = "ImageStore"
  private static let testFolder = "TestImageStore"

  /// Any program can set the environment of an app it opens, or of every app this
  /// Mac user opens later. A Developer ID build therefore ignores the override.
  init?(
    info: [String: Any], environment: [String: String], support: URL = PlayerPaths.support,
    transport: any ImageTransport = ImageSession(), androidKey: String? = nil, signing: any SignatureChecking = SystemSignatures()
  ) {
    let url: String
    let pins: [String]
    if let override = environment["EMULATTE_IMAGE_MANIFEST_URL"],
      let key = environment["EMULATTE_IMAGE_PUBLIC_KEY"], signing.isDevelopmentBuild
    {
      url = override
      pins = [key]
      testing = true
      root = support.appending(path: Self.testFolder)
    } else {
      guard let address = info["EmulatteImageManifestURL"] as? String,
        let bundled = info["EmulatteImagePublicKeys"] as? [String]
      else { return nil }
      url = address
      pins = bundled
      testing = false
      root = support.appending(path: Self.folder)
    }
    guard let manifest = URL(string: url), manifest.lastPathComponent == "manifest.json",
      manifest.host != nil, manifest.query == nil, manifest.fragment == nil,
      !pins.isEmpty,
      let keys = try? pins.map({ try P256.Signing.PublicKey(pemRepresentation: $0) }),
      let version = info["CFBundleShortVersionString"] as? String
    else { return nil }
    base = manifest.deletingLastPathComponent()
    self.keys = keys
    appVersion = version
    self.support = support
    self.transport = transport
    floors = Result { try ReleaseFloors.read(info, isRelease: !signing.isDevelopmentBuild) }
    // A signed app always carries a key. If it doesn't, no package can be right.
    self.androidKey = androidKey ?? (signing.isDevelopmentBuild ? nil : "")
  }

  private func store(using transport: any ImageTransport) throws -> ImageStore {
    let floors = try floors.get()
    return ImageStore(
      root: root, keys: keys, appVersion: appVersion, androidKey: androidKey,
      minimumSequence: floors?.imageSequence ?? 1, minimumRollbackIndex: floors?.rollbackIndex ?? 0,
      transport: transport)
  }

  /// The store applies the same rules to what it downloads.
  private func accepts(_ release: ImageRelease) throws -> Bool {
    let floors = try floors.get()
    return release.sequence >= floors?.imageSequence ?? 1
      && release.android.rollbackIndex >= floors?.rollbackIndex ?? 0
      && (androidKey == nil || androidKey == release.android.avbKeySha256)
  }

  var images: URL { root.appending(path: "Images") }

  /// Nil also when the pinned keys don't confirm the record, as after a key change.
  /// Installing a release repairs that.
  private func installed() throws -> ImageRelease? {
    do {
      return try store(using: transport).installed()
    } catch ImageStoreError.untrustedRecord {
      return nil
    }
  }

  /// The signed identity that an import from a download folder must have. The
  /// store checked those files when it saved them, and they can have changed since.
  /// Nil for a folder the user chose.
  static func identity(
    of images: URL, source: ImageSource?, support: URL = PlayerPaths.support
  ) throws -> String? {
    let path = images.standardizedFileURL.path
    guard [folder, testFolder].contains(where: {
      support.appending(path: "\($0)/Images").standardizedFileURL.path == path
    }) else { return nil }
    guard let source, source.images.standardizedFileURL.path == path,
      let release = try source.installed(), try source.accepts(release)
    else {
      throw PlayerError(
        "Emulatte can't confirm the downloaded images. Download Android again, or choose another image folder in Runtime.")
    }
    return release.identity
  }

  func check(selection: InstanceSelection?) async throws -> ImageOffer? {
    let preview = ImageSourcePreview(transport)
    let store = try store(using: preview)
    let installed = try installed()
    let release = try await store.release(at: base)
    if let selection, let installed, release.sequence == installed.sequence,
      installed.identity == selection.digest
    {
      return nil
    }
    try Task.checkCancellation()
    return try ImageOffer(
      release: release, selection: selection, isRepair: selection != nil && installed == nil,
      leavesInstance: selection == nil
        && InstanceStore(support: support).hasInstance(otherThan: release.identity),
      sizes: preview.sizes(on: support))
  }

  func install(
    _ offer: ImageOffer, dataSizeGiB: Int, progress: AsyncStream<ImageProgress>.Continuation
  ) async throws -> InstanceSelection {
    // Finish the stream even if the session lock fails before install starts.
    defer { progress.finish() }
    guard offer.canInstall else { throw ImageStoreError.downgrade }
    // Don't download a gigabyte first and then refuse the disk.
    if offer.selection == nil { try InstanceStore.validateDataSize(dataSizeGiB) }
    let lock = try SessionLock(support: support)
    defer { withExtendedLifetime(lock) {} }
    let store = try store(using: transport)
    let release = try await store.install(from: base, expecting: offer.release, progress: progress)
    if let selection = offer.selection { return selection }
    try Task.checkCancellation()
    return try InstanceStore(support: support).resolve(
      source: store.images, names: Array(release.hashes.keys), selection: nil,
      dataSizeGiB: dataSizeGiB, expecting: release.identity)
  }
}

public struct ImageOffer: Sendable {
  let release: ImageRelease
  let selection: InstanceSelection?
  /// The store has no record it can confirm for the images in use.
  public let isRepair: Bool
  /// Another instance keeps its own disk, and this release starts with an empty one.
  public let leavesInstance: Bool
  let sizes: (download: Int, space: Int)

  public var version: String { release.version }
  public var sequence: Int { release.sequence }
  public var isUpdate: Bool { selection != nil }
  public var canInstall: Bool { selection == nil || selection?.digest == release.identity }
  public var downloadBytes: Int { sizes.download }
  public var spaceBytes: Int { sizes.space }
}
