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
  /// Where test images come from, for the person to read. Nil outside testing.
  let testPlace: String?
  /// A check can find the release after the local package has been replaced.
  /// Only the instance that asked for it may use the answer.
  var recovered: (id: UUID, release: InstanceRecord.Release)?

  /// Any program can set the environment of an app it opens, or of every app this
  /// Mac user opens later. A Developer ID build therefore ignores the override.
  init?(
    info: [String: Any], environment: [String: String], support: URL = PlayerPaths.support,
    transport: any ImageTransport = ImageSession(), androidKey: String? = nil, signing: any SignatureChecking = SystemSignatures()
  ) {
    let url: String
    let pins: [String]
    let fromEnvironment: Bool
    if let override = environment["EMULATTE_IMAGE_MANIFEST_URL"],
      let key = environment["EMULATTE_IMAGE_PUBLIC_KEY"], signing.isDevelopmentBuild
    {
      url = override
      pins = [key]
      fromEnvironment = true
    } else {
      guard let address = info["EmulatteImageManifestURL"] as? String,
        let bundled = info["EmulatteImagePublicKeys"] as? [String]
      else { return nil }
      url = address
      pins = bundled
      fromEnvironment = false
    }
    testing = fromEnvironment
    root = (fromEnvironment ? PlayerData.Support.testImages : .images).inFolder(support)
    guard let manifest = URL(string: url), manifest.lastPathComponent == "manifest.json",
      manifest.query == nil, manifest.fragment == nil, !pins.isEmpty,
      let keys = try? pins.map({ try P256.Signing.PublicKey(pemRepresentation: $0) }),
      let version = info["CFBundleShortVersionString"] as? String
    else { return nil }
    if fromEnvironment, manifest.isFileURL {
      // A development build can read a package from a folder, without a server.
      let folder = manifest.deletingLastPathComponent()
      base = LocalPackage.base
      self.transport = LocalPackage(folder: folder)
      testPlace = folder.path
    } else {
      guard let host = manifest.host() else { return nil }
      base = manifest.deletingLastPathComponent()
      self.transport = transport
      testPlace = fromEnvironment ? host : nil
    }
    self.keys = keys
    appVersion = version
    self.support = support
    floors = Result { try ReleaseFloors.read(info, isRelease: !signing.isDevelopmentBuild) }
    // A signed app always carries a key. If it doesn't, no package can be right.
    self.androidKey = androidKey ?? (signing.isDevelopmentBuild ? nil : "")
  }

  private func store() throws -> ImageStore {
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

  var images: URL { ImageFiles.Folder.current.url(in: root) }

  /// Nil also when the pinned keys don't confirm the record, as after a key change.
  /// Installing a release repairs that.
  func installed(verifyingSystemImages: Bool = false) throws -> ImageRelease? {
    do {
      return try store().installed(verifyingSystemImages: verifyingSystemImages)
    } catch ImageStoreError.untrustedRecord, ImageStoreError.imageMismatch {
      return nil
    }
  }

  /// Releases that the store vouches for. They name the release of an instance
  /// whose own record has lost it.
  var knownReleases: [InstanceRecord.Release] {
    guard let release = try? installed(), (try? accepts(release)) == true else { return [] }
    return [InstanceRecord.Release(release)]
  }

  func knownReleases(for id: UUID) -> [InstanceRecord.Release] {
    guard let recovered, recovered.id == id else { return knownReleases }
    return [recovered.release] + knownReleases
  }

  /// The signed release that a first start from a download folder installs. The
  /// files may have changed since the download. Nil for a folder the user chose.
  static func release(
    of images: URL, source: ImageSource?, support: URL = PlayerPaths.support
  ) throws -> ImageRelease? {
    let path = images.standardizedFileURL.path
    guard [PlayerData.Support.images, .testImages].contains(where: {
      ImageFiles.Folder.current.url(in: $0.inFolder(support)).standardizedFileURL.path == path
    }) else { return nil }
    guard let source, source.images.standardizedFileURL.path == path,
      let release = try source.installed(verifyingSystemImages: true), try source.accepts(release)
    else {
      let retry = source?.images.standardizedFileURL.path == path
        ? "click \(RuntimeLabels.download) again if it’s available, or choose another folder with Android system files."
        : "choose another folder with Android system files."
      throw PlayerError("Emulatte couldn’t verify the downloaded files. In \(RuntimeLabels.page), \(retry)")
    }
    return release
  }

  struct Check: Sendable {
    var offer: ImageOffer?
    var recovered: InstanceRecord.Release?
  }

  /// A signed manifest can identify an update without downloading its images.
  func check(instance: InstanceSnapshot?) async throws -> Check {
    let preview = try await store().preview(at: base)
    let release = preview.release
    try Task.checkCancellation()
    let kind: ImageOffer.Kind
    if let instance {
      switch instance.decision(for: release) {
      case .upToDate: return Check()
      case .firstInstall:
        if instance.record.release == InstanceRecord.Release(release) {
          do {
            if try installed(verifyingSystemImages: true) == release { return Check() }
          } catch ImageStoreError.updateRequired {
            // The preview already checked this app against the offered manifest.
          }
          kind = .repair
        } else {
          kind = .install(leavesInstance: false)
        }
      case .inPlace: kind = .update
      case .refused(.pending) where instance.state.current?.label == release.identity:
        if instance.pendingFingerprint != nil { return Check() }
        let note = InstanceRecord.Release(release)
        if note.identifiesPending(instance.state, previous: instance.record.release) {
          return Check(recovered: note)
        }
        kind = .refused(.pending)
      case .refused(let refusal): kind = .refused(refusal)
      }
    } else {
      kind = .install(
        leavesInstance: InstanceStore(support: support).hasInstance(otherThan: nil))
    }
    let wentBack = instance?.record.wentBack.flatMap { $0.identity == release.identity ? $0 : nil }
    let offer = ImageOffer(preview: preview, instance: instance?.id, kind: kind, wentBack: wentBack)
    return Check(offer: offer)
  }

  /// Downloads the offer. A first install then makes the instance's record, and
  /// the engine makes its disks at the first start. An update then runs the
  /// engine's `update`, after which the new release waits for its first start.
  /// The store keeps one package, so the download replaces the old release's.
  /// Going back doesn't need it, because the engine keeps the old images.
  func install(
    _ offer: ImageOffer, storageGB: Int, tools: InstanceTools? = nil,
    progress: AsyncStream<ImageProgress>.Continuation
  ) async throws -> (selection: InstanceSelection, created: InstanceFolder?) {
    // Finish the stream even if the session lock fails before install starts.
    defer { progress.finish() }
    guard offer.canInstall else {
      throw PlayerError(offer.refusal ?? "This release can't be installed.")
    }
    // Don't download a gigabyte first and then refuse the disk.
    if offer.instance == nil { try AndroidStorage.validate(storageGB) }
    let store = try store()
    let release: ImageRelease
    do {
      let session = try SessionLock(support: support)
      defer { withExtendedLifetime(session) {} }
      release = try await store.install(from: base, expecting: offer.release, progress: progress)
    }
    try Task.checkCancellation()
    let instances = InstanceStore(support: support)
    guard let id = offer.instance else {
      let setup = try instances.createForSetup(release: InstanceRecord.Release(release))
      return (InstanceSelection(id: setup.record.id), setup.folder)
    }
    if offer.kind == .repair {
      // Repair replaces the package alone. Never change an instance that may
      // have started or selected another release since this offer was made.
      guard try instances.record(of: id).record.release == InstanceRecord.Release(release) else {
        throw PlayerError("This Android instance changed. Check for updates again.")
      }
      return (InstanceSelection(id: id), nil)
    }
    guard let tools, tools.store.directory(id) == instances.directory(id) else {
      throw PlayerError("Emulatte couldn’t prepare this Android instance. Check for updates again. If this keeps happening, reinstall Emulatte.")
    }
    let isUpdate = offer.isUpdate
    try await onOwnThread {
      if isUpdate {
        try store.withInstalledImages(for: release) { images in
          let result = try tools.update(id, images: images, release: release)
          if let refusal = result.refusal {
            throw PlayerError(UpdateText.explain(update: refusal, after: result.after))
          }
        }
      } else {
        try tools.selectForFirstStart(release, of: id)
      }
    }
    return (InstanceSelection(id: id), nil)
  }
}

public struct ImageOffer: Sendable {
  enum Kind: Equatable, Sendable {
    /// A new Android with an empty data disk.
    case install(leavesInstance: Bool)
    /// Restore the package the instance has already selected for its first start.
    case repair
    /// Replaces the system of an instance and keeps its data.
    case update
    case refused(UpdateDecision.Refusal)
  }

  let preview: ImagePreview
  var release: ImageRelease { preview.release }
  /// The instance that the offer is for. Nil makes a new one.
  let instance: UUID?
  let kind: Kind
  /// The instance went back from this very release before.
  let wentBack: InstanceRecord.WentBack?

  public var version: String { release.version }
  public var sequence: Int { release.sequence }
  /// A failed first-start check ruled out trusting the saved images by size alone.
  public var downloadBytes: Int { kind == .repair ? fullDownloadBytes : preview.downloadBytes }
  public var fullDownloadBytes: Int { preview.fullDownloadBytes }
  public var spaceBytes: Int { preview.cleanInstallBytes }
  public var isUpdate: Bool { kind == .update }
  public var canInstall: Bool { refusal == nil }
  /// Why this release can't update the instance, and what the person can do.
  public var refusal: String? {
    if case .refused(let refusal) = kind { return refusal.explanation }
    return nil
  }
  /// Another instance keeps its own disk, and this release starts with an empty one.
  public var leavesInstance: Bool { kind == .install(leavesInstance: true) }
  public var wentBackNote: String? {
    wentBack.map {
      $0.automatic
        ? "This release failed its check on this Mac before, and Emulatte went back. Installing it again will likely end the same way. A newer release may fix it."
        : "You went back from this release before. Installing it again keeps your apps and data as they are now."
    }
  }
}

/// Serves a package from a folder on this Mac, for a development build that
/// tests images without a server. The store checks the signature and every
/// hash as it does for a download.
struct LocalPackage: ImageTransport {
  /// The store asks for HTTPS addresses. No request leaves the Mac.
  static let base = URL(string: "https://package.invalid/")!
  let folder: URL

  func get(
    _ request: URLRequest, response: (HTTPURLResponse) throws -> Int,
    body: (Data) throws -> Void
  ) async throws {
    guard let url = request.url else { throw ImageStoreError.download }
    let parts = url.path.split(separator: "/").map(String.init)
    guard !parts.isEmpty, !parts.contains(".."), !parts.contains("."),
      let data = try? Data(
        contentsOf: parts.reduce(folder) { $0.appending(path: $1) }, options: .mappedIfSafe)
    else { throw ImageStoreError.download }
    var start = 0
    var headers = [String: String]()
    if let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes="),
      range.hasSuffix("-"), let offset = Int(range.dropFirst(6).dropLast()), offset > 0,
      offset < data.count
    {
      start = offset
      headers["Content-Range"] = "bytes \(offset)-\(data.count - 1)/\(data.count)"
    }
    headers["Content-Length"] = String(data.count - start)
    guard let reply = HTTPURLResponse(
      url: url, statusCode: start > 0 ? 206 : 200, httpVersion: "HTTP/1.1", headerFields: headers)
    else { throw ImageStoreError.download }
    let limit = try response(reply)
    guard limit >= 0 else { throw ImageStoreError.tooLarge }
    let rest = data.dropFirst(start)
    var sent = 0
    while sent < min(limit, rest.count) {
      try Task.checkCancellation()
      let count = min(1 << 20, min(limit, rest.count) - sent)
      try body(Data(rest.dropFirst(sent).prefix(count)))
      sent += count
    }
    if rest.count > limit {
      // One more byte tells the store that the file is longer than it allows.
      try body(Data(rest.dropFirst(limit).prefix(1)))
      throw ImageStoreError.tooLarge
    }
  }
}
