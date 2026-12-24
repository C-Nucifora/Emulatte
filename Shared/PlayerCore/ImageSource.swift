import CryptoKit
import Foundation
import ImageStore

public struct ImageSource: Sendable {
  // Raise this to the oldest release a new installation may accept.
  static let minimumSequence = 1

  let base: URL
  let keys: [P256.Signing.PublicKey]
  let appVersion: String
  let support: URL
  let transport: any ImageTransport
  let minimum: Int
  let root: URL
  /// The address and key came from the environment, not from the signed app.
  let testing: Bool

  private static let folder = "ImageStore"
  private static let testFolder = "TestImageStore"

  /// Any program can set the environment of an app it opens, or of every app this
  /// Mac user opens later. A Developer ID build therefore ignores the override.
  init?(
    info: [String: Any], environment: [String: String], support: URL = PlayerPaths.support,
    transport: any ImageTransport = ImageSession(), minimum: Int = minimumSequence,
    signing: any SignatureChecking = SystemSignatures()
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
    self.minimum = minimum
  }

  private func store(using transport: any ImageTransport) -> ImageStore {
    ImageStore(root: root, keys: keys, appVersion: appVersion, transport: transport)
  }

  var images: URL { root.appending(path: "Images") }

  func check(selection: InstanceSelection?) async throws -> ImageOffer? {
    let preview = ImageSourcePreview(transport)
    let store = store(using: preview)
    let installed = try store.installed()
    let release = try await store.release(at: base)
    guard release.sequence >= minimum else { throw ImageStoreError.downgrade }
    if let selection {
      guard let installed else { throw ImageStoreError.untrustedRecord }
      if release.sequence == installed.sequence, installed.identity == selection.digest { return nil }
    }
    try Task.checkCancellation()
    return try ImageOffer(
      release: release, selection: selection, sizes: preview.sizes(on: support))
  }

  func install(
    _ offer: ImageOffer, dataSizeGiB: Int, progress: AsyncStream<ImageProgress>.Continuation
  ) async throws -> InstanceSelection {
    // Finish the stream even if the session lock fails before install starts.
    defer { progress.finish() }
    guard offer.canInstall, offer.release.sequence >= minimum else { throw ImageStoreError.downgrade }
    let lock = try SessionLock(support: support)
    defer { withExtendedLifetime(lock) {} }
    let store = store(using: transport)
    let release = try await store.install(from: base, expecting: offer.release, progress: progress)
    if let selection = offer.selection { return selection }
    try Task.checkCancellation()
    let selection = try InstanceStore(support: support).resolve(
      source: store.images, names: Array(release.hashes.keys), selection: nil,
      dataSizeGiB: dataSizeGiB)
    guard selection.digest == release.identity else { throw ImageSourceError.copyChanged }
    return selection
  }
}

enum ImageSourceError: Error {
  case copyChanged
}

public struct ImageOffer: Sendable {
  let release: ImageRelease
  let selection: InstanceSelection?
  let sizes: (download: Int, space: Int)

  public var version: String { release.version }
  public var sequence: Int { release.sequence }
  public var isUpdate: Bool { selection != nil }
  public var canInstall: Bool { selection == nil || selection?.digest == release.identity }
  public var downloadBytes: Int { sizes.download }
  public var spaceBytes: Int { sizes.space }
}
