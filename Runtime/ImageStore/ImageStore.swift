import CryptoKit
import Darwin
import Foundation
import RecordIO

public struct ImageProgress: Sendable {
  public enum Step: Sendable {
    case manifest, checkingSpace, downloading, assembling, verifying, publishing, complete
  }

  public let step: Step
  public let bytesDone: Int
  public let bytesTotal: Int
}

package struct ImagePreview: Sendable {
  package let release: ImageRelease
  package let downloadBytes: Int
  package let fullDownloadBytes: Int
  package let cleanInstallBytes: Int
}

public struct ImageStore: Sendable {
  private let storage: Storage
  private let keys: [P256.Signing.PublicKey]
  private let appVersion: String
  private let androidKey: String?
  private let minimumSequence: Int
  private let minimumRollbackIndex: Int
  private let transport: any ImageTransport

  public var images: URL { storage.current }

  enum Checkpoint: CaseIterable {
    case prepared, downloaded, assembled, verified, recorded, published
  }

  var checkpoint: @Sendable (Checkpoint) throws -> Void = { _ in }
  var backoff: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  var freeSpace: @Sendable (URL) throws -> Int = { url in
    let volume = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
    let reading = volume?.volumeAvailableCapacity.map(Int64.init)
    guard let free = VolumeSpace.bytes([reading], at: url) else {
      throw ImageStoreError.freeSpaceUnknown
    }
    return Int(clamping: free)
  }

  /// `androidKey` is the SHA-256 of the Android public key in the app, or nil
  /// in a development build, whose engine checks no images. `minimumSequence`
  /// is the oldest release this app takes, also from a user who asks for less.
  /// The engine wouldn't start images below `minimumRollbackIndex`.
  public init(
    root: URL, keys: [P256.Signing.PublicKey], appVersion: String, androidKey: String? = nil,
    minimumSequence: Int = 1, minimumRollbackIndex: Int = 0, transport: any ImageTransport = ImageSession()
  ) {
    storage = Storage(root: root)
    self.keys = keys
    self.appVersion = appVersion
    self.androidKey = androidKey
    self.minimumSequence = minimumSequence
    self.minimumRollbackIndex = minimumRollbackIndex
    self.transport = transport
  }

  /// An older app can still identify a release from its signed record.
  /// Before copying its images, check the app version and verify the system files.
  public func installed(verifyingSystemImages: Bool = false) throws(ImageStoreError) -> ImageRelease? {
    do {
      return try storage.installed(
        keys: keys, verifyingSystemImagesFor: verifyingSystemImages ? appVersion : nil)?.release
    } catch { throw Self.failure(error) }
  }

  /// Keep a freshly verified folder in place until the engine has copied it.
  /// Another install can replace Images between install() returning and this call.
  public func withInstalledImages<Result>(
    for release: ImageRelease, _ use: (URL) throws -> Result
  ) throws -> Result {
    let fd = try storage.lock()
    defer { storage.unlock(fd) }
    guard try installed(verifyingSystemImages: true) == release else {
      throw ImageStoreError.releaseChanged
    }
    return try use(images)
  }

  private func downloader(_ base: URL) -> Downloader {
    Downloader(base: base, transport: transport, backoff: backoff)
  }

  private func checkedManifest(_ downloader: Downloader, allowDowngrade: Bool) async throws
    -> (manifest: Manifest, installed: Manifest?)
  {
    let manifest = try await downloader.manifest(keys: keys, appVersion: appVersion)
    if let androidKey, manifest.release.android.avbKeySha256 != androidKey {
      throw ImageStoreError.otherAndroidKey
    }
    guard manifest.release.sequence >= minimumSequence else {
      throw ImageStoreError.belowMinimum(minimumSequence)
    }
    guard manifest.release.android.rollbackIndex >= minimumRollbackIndex else {
      throw ImageStoreError.belowRollbackMinimum(minimumRollbackIndex)
    }
    let installed: Manifest?
    do {
      installed = try storage.installed(keys: keys)
    } catch ImageStoreError.untrustedRecord {
      // Installing repairs the record. Deleting the folder would have the same effect.
      installed = nil
    }
    if let installed = installed?.release {
      let release = manifest.release
      if release.sequence < installed.sequence, !allowDowngrade {
        throw ImageStoreError.downgrade
      }
      if release.sequence == installed.sequence, release.identity != installed.identity {
        throw ImageStoreError.sequenceConflict(release.sequence)
      }
    }
    return (manifest, installed)
  }

  /// Compare the identity with an existing Android instance before downloading images.
  public func release(at base: URL, allowDowngrade: Bool = false) async throws(ImageStoreError)
    -> ImageRelease
  {
    do {
      return try await checkedManifest(downloader(base), allowDowngrade: allowDowngrade).manifest.release
    } catch {
      throw Self.failure(error)
    }
  }

  /// Estimate reuse from the signed records and file metadata. Only installation
  /// can confirm that the images clone and their contents still match.
  package func preview(at base: URL) async throws(ImageStoreError) -> ImagePreview {
    do {
      let (manifest, old) = try await checkedManifest(downloader(base), allowDowngrade: false)
      return try storage.preview(manifest, replacing: old)
    } catch {
      throw Self.failure(error)
    }
  }

  /// Pass the release the user saw as `expecting`. The server can offer another one by now.
  /// Owns the continuation for this installation and finishes it on every exit.
  public func install(
    from base: URL, expecting: ImageRelease? = nil, allowDowngrade: Bool = false,
    progress: AsyncStream<ImageProgress>.Continuation? = nil
  ) async throws(ImageStoreError) -> ImageRelease {
    defer { progress?.finish() }
    do {
      try Task.checkCancellation()
      let fd = try storage.lock()
      defer { storage.unlock(fd) }
      let folders = try InstallFolders(storage, rootFD: fd)
      let downloader = downloader(base)
      func report(_ step: ImageProgress.Step, _ done: Int = 0, _ total: Int = 0) {
        progress?.yield(ImageProgress(step: step, bytesDone: done, bytesTotal: total))
      }
      func finishStep(_ step: Checkpoint) throws {
        try checkpoint(step)
        try folders.check(published: step == .published)
      }
      // After the rename, Staging may contain the previous installation.
      var published = false
      defer { if !published { folders.cleanUp(published: false) } }
      try finishStep(.prepared)
      report(.manifest)
      let (manifest, old) = try await checkedManifest(downloader, allowDowngrade: allowDowngrade)
      try folders.check()
      let release = manifest.release
      if let expecting, release != expecting { throw ImageStoreError.releaseChanged }
      let record = try manifest.record.encoded()
      let total = manifest.images.reduce(0) { $0 + $1.size }
      var checked = 0
      let rebuilding = try manifest.images.compactMap { image in
        try Task.checkCancellation()
        try folders.check()
        let previous = old?.images.first { $0.name == image.name }
        let plan = try folders.plan(image, replacing: previous) { count in
          report(.verifying, checked + count, total)
        }
        checked += image.size
        return plan
      }
      report(.checkingSpace)
      try folders.check()
      var replacements = ChunkReplacements()
      let missing = try folders.missing(for: rebuilding, replacements: &replacements)
      try storage.checkSpace(
        images: rebuilding, missing: missing, record: record,
        available: freeSpace(storage.root))

      let compressed = missing.reduce(0) { $0 + $1.compressedSize }
      var done = 0
      report(.downloading, 0, compressed)
      for chunk in missing {
        try await folders.download(chunk, using: downloader, replacements: &replacements) { count in
          report(.downloading, done + count, compressed)
        }
        done += chunk.compressedSize
      }
      try finishStep(.downloaded)

      let bytes = rebuilding.reduce(0) { $0 + $1.size }
      done = 0
      report(.assembling, 0, bytes)
      for image in rebuilding {
        try Task.checkCancellation()
        try folders.check()
        try await folders.assemble(image, downloader: downloader, replacements: &replacements) { count in
          report(.assembling, done + count, bytes)
        }
        done += image.size
      }
      try finishStep(.assembled)

      done = 0
      report(.verifying, 0, bytes)
      for image in rebuilding {
        try folders.verify(image) { count in report(.verifying, done + count, bytes) }
        done += image.size
      }
      try finishStep(.verified)
      try folders.save(record)
      try finishStep(.recorded)
      try Task.checkCancellation()
      report(.publishing)
      do {
        try folders.publish()
      } catch ImageStoreError.publicationUnconfirmed {
        published = true
        throw ImageStoreError.publicationUnconfirmed
      }
      published = true
      try finishStep(.published)
      // A crash or cleanup failure here leaves the old set in Staging.
      folders.cleanUp(published: true)
      try folders.check(published: true)
      report(.complete, total, total)
      return release
    } catch {
      throw Self.failure(error)
    }
  }

  private static func failure(_ error: any Error) -> ImageStoreError {
    if case ImageStoreError.publicationUnconfirmed = error { return .publicationUnconfirmed }
    if error is CancellationError || Task.isCancelled { return .cancelled }
    if let failure = error as? ImageStoreError { return failure }
    return FullDisk.isCause(of: error) ? .diskFull : .storage
  }
}
