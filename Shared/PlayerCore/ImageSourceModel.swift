import Foundation
import ImageStore
import Observation

@MainActor
@Observable
public final class ImageSourceModel {
  public private(set) var source: ImageSource
  private var installation: Task<Void, Never>?
  public private(set) var offer: ImageOffer?
  private var checkedInstance: InstanceSnapshot?
  public private(set) var message: String?
  private var checkTask: Task<ImageSource.Check, any Error>?
  public var checking: Bool { checkTask != nil }
  /// Cancel was clicked, and the current step has yet to stop.
  public private(set) var cancelling = false
  public private(set) var step: String?
  public private(set) var bytesDone = 0
  public private(set) var bytesTotal = 0
  public var installing: Bool { installation != nil }

  public static func configured() -> ImageSourceModel? {
    ImageSource(
      info: Bundle.main.infoDictionary ?? [:], environment: ProcessInfo.processInfo.environment,
      androidKey: BundledRuntime.current?.avbKeyDigest
    ).map(ImageSourceModel.init)
  }

  init(source: ImageSource) { self.source = source }

  /// The host or folder that the environment chose in place of the publisher's.
  public var testHost: String? { source.testPlace }

  public func manages(_ images: URL?) -> Bool {
    images?.path == source.images.path
  }

  /// A new selection or engine state can arrive before its check begins.
  public func offer(for instance: InstanceSnapshot?) -> ImageOffer? {
    checkedInstance == instance ? offer : nil
  }

  /// `instance` is the one that starts next, as the engine describes it. Nil
  /// offers a first install.
  public func check(instance: InstanceSnapshot?, onRecovery: @MainActor () -> Void = {}) async {
    guard !installing else { return }
    checkTask?.cancel()
    message = nil
    offer = nil
    let task = Task { [source] in try await source.check(instance: instance) }
    checkTask = task
    let result = await withTaskCancellationHandler {
      await task.result
    } onCancel: {
      task.cancel()
    }
    // The user cancelled this one, or a newer check replaced it.
    guard checkTask == task else { return }
    checkTask = nil
    // The page closed. It checks again when it opens.
    guard !Task.isCancelled else { return }
    switch result {
    case .success(let found):
      checkedInstance = instance
      offer = found.offer
      if let instance, let note = found.recovered {
        source.recovered = (instance.id, note)
        onRecovery()
      }
    case .failure(ImageStoreError.download):
      message = instance == nil
        ? "Emulatte couldn’t check the Android download. Check your connection and try again."
        : "Emulatte couldn’t check for Android updates. Check your connection and try again."
    case .failure(let error): message = Self.explain(error)
    }
  }

  // Keep the download alive when the library switches pages.
  @discardableResult
  /// `use` gets the image folder, the instance and whether an update now waits
  /// for its first start.
  public func install(
    settings: RuntimeConfiguration,
    onFailure: @escaping @MainActor () -> Void = {},
    use: @escaping @MainActor (URL, InstanceSelection, Bool) -> Void
  ) -> Task<Void, Never>? {
    installForStart(settings: settings, onFailure: onFailure) { images, selection, updated, _ in
      use(images, selection, updated)
    }
  }

  /// Only a download that created a new instance can supply its first-start folder.
  @discardableResult
  package func installForStart(
    settings: RuntimeConfiguration,
    onFailure: @escaping @MainActor () -> Void = {},
    use: @escaping @MainActor (URL, InstanceSelection, Bool, InstanceFolder?) -> Void
  ) -> Task<Void, Never>? {
    guard !installing, !checking, let offer, offer.canInstall,
      settings.mode == .managed, settings.selection?.id == offer.instance,
      settings.images == nil || manages(settings.images)
    else { return nil }
    message = nil
    step = "Checking the release"
    bytesDone = 0
    bytesTotal = 0
    let task = Task {
      var failed = false
      defer {
        step = nil
        cancelling = false
        installation = nil
        if failed { onFailure() }
      }
      let (events, sink) = AsyncStream.makeStream(
        of: ImageProgress.self, bufferingPolicy: .bufferingNewest(1))
      async let result = Self.install(offer, from: source, settings: settings, progress: sink)
      for await event in events {
        step = Self.title(event.step)
        bytesDone = event.bytesDone
        bytesTotal = event.bytesTotal
      }
      if offer.isUpdate {
        // The download is done. The engine now makes the new disks beside the old ones.
        step = "Installing the update"
        bytesTotal = 0
      }
      do {
        let (selection, created) = try await result
        if offer.isUpdate { try Task.checkCancellation() }
        self.offer = nil
        use(source.images, selection, offer.isUpdate, created)
      } catch {
        failed = true
        // Cancellation or a failed state query can come after the engine
        // switched disks. A retry needs a fresh offer for this instance.
        if offer.instance != nil {
          self.offer = nil
        } else if let failure = error as? ImageStoreError, failure != .cancelled {
          self.offer = nil
        }
        message = offer.isUpdate && Task.isCancelled
          ? "Setup stopped. If the update is waiting, start Android to finish it. Otherwise, check for updates again."
          : Self.explain(error)
      }
    }
    installation = task
    return task
  }

  /// An update needs the engine, which takes a moment to check. Keep that off
  /// the main actor.
  private nonisolated static func install(
    _ offer: ImageOffer, from source: ImageSource, settings: RuntimeConfiguration,
    progress: AsyncStream<ImageProgress>.Continuation
  ) async throws -> (selection: InstanceSelection, created: InstanceFolder?) {
    let tools: InstanceTools?
    do {
      tools = offer.instance != nil && offer.kind != .repair
        ? try await onOwnThread { try settings.instanceTools() } : nil
    } catch {
      progress.finish()
      throw error
    }
    return try await source.install(
      offer, storageGB: settings.storageGB, tools: tools, progress: progress)
  }

  public func cancel() {
    if let checkTask {
      checkTask.cancel()
      // Don't wait for a server that may never answer.
      self.checkTask = nil
      message = "Emulatte stopped checking. Check again when you're ready."
    } else if let installation {
      cancelling = true
      installation.cancel()
    }
  }

  private static func title(_ step: ImageProgress.Step) -> String {
    switch step {
    case .manifest: "Checking the release"
    case .checkingSpace: "Checking free space"
    case .downloading: "Downloading Android"
    case .assembling: "Unpacking Android"
    case .verifying: "Checking the Android system files"
    case .publishing: "Saving the Android system files"
    case .complete: "Preparing the Android instance"
    }
  }

  static func explain(_ error: any Error) -> String {
    if error is CancellationError { return explain(ImageStoreError.cancelled) }
    // These already say what to do.
    if let failure = error as? PlayerError { return failure.message }
    guard let failure = error as? ImageStoreError else {
      let failure = error as NSError
      // An NSError domain should be an identifier, but can be any string.
      let domain = failure.domain.wholeMatch(of: /[A-Za-z0-9_.-]+/) == nil
        ? "" : DiagnosticsBundle.redact(failure.domain, includeApps: true, excludePaths: true)
      SetupDiagnostics.record(.installation(
        domain: domain.isEmpty ? "<details removed>" : domain, code: failure.code))
      if FullDisk.isCause(of: failure) {
        return "There isn’t enough space on this Mac to finish setting up Android. Free up space and try again."
      }
      return "Emulatte couldn’t finish setting up Android. \(RuntimeLabels.restartMac)"
    }
    switch failure {
    case .insecureURL:
      return "Emulatte needs an HTTPS address to download Android. Update or reinstall Emulatte."
    case .download:
      return "The download failed. Check your connection and try again."
    case .tooLarge:
      return "The release information is too large. Check for a newer release."
    case .badSignature:
      return "Emulatte could not verify the signature. Update Emulatte and try again."
    case .badManifest:
      return "The Android download is invalid. Check for a newer release."
    case .updateRequired(let version):
      return "Update Emulatte to version \(version) or later to use this version of Android."
    case .otherAndroidKey:
      return "This Android download is for another version of Emulatte. Update Emulatte and try again."
    case .belowMinimum, .belowRollbackMinimum:
      return "This Android release is too old for this version of Emulatte. Check for a newer release."
    case .downgrade:
      return "This Android release is too old. Check for a newer release."
    case .releaseChanged:
      return "The release changed. Check the new download size and try again."
    case .sequenceConflict(let sequence):
      return "Release \(sequence) has conflicting Android system files. Wait for a newer release."
    case .damagedChunk:
      return "Part of the download is damaged. Try the download again."
    case .invalidXZ:
      return "Part of the download could not be unpacked. Check for a newer release."
    case .decoderMemory:
      return "This package needs too much memory to unpack. Check for a newer release."
    case .imageMismatch(let name):
      return "The copy of \(name) failed verification. Try the download again."
    case .insufficientSpace(let required, let available):
      return "Android needs \(required) bytes and \(available) are free. Free up space and try again."
    case .busy:
      return "Another Android installation is running. Wait for it to finish and try again."
    case .untrustedRecord:
      return "Emulatte could not verify the installed release. Download it again to repair it."
    case .publicationUnconfirmed:
      return "Emulatte couldn’t confirm that it saved the Android system files. Check the disk and download Android again."
    case .destinationChanged:
      return failure.localizedDescription
    case .storage:
      return "Emulatte couldn’t save the Android system files. Check disk space and folder permissions, then try again."
    case .diskFull:
      return "There isn’t enough space available to save the Android system files. Free up space and try again."
    case .freeSpaceUnknown:
      return "Emulatte couldn’t check the available space on this Mac, so it didn’t download the Android system files. Try again. If this keeps happening, restart your Mac."
    case .cancelled:
      return "Setup stopped. Choose the download again to resume."
    }
  }
}
