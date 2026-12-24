import Foundation
import ImageStore
import Observation

@MainActor
@Observable
public final class ImageSourceModel {
  public let source: ImageSource
  private var installation: Task<Void, Never>?
  public private(set) var offer: ImageOffer?
  public private(set) var message: String?
  public private(set) var checking = false
  public private(set) var step: String?
  public private(set) var bytesDone = 0
  public private(set) var bytesTotal = 0
  public var installing: Bool { installation != nil }

  public static func configured() -> ImageSourceModel? {
    ImageSource(
      info: Bundle.main.infoDictionary ?? [:], environment: ProcessInfo.processInfo.environment
    ).map(ImageSourceModel.init)
  }

  init(source: ImageSource) { self.source = source }

  /// The host that the environment chose in place of the publisher's.
  public var testHost: String? { source.testing ? source.base.host() : nil }

  public func manages(_ images: URL?) -> Bool {
    images?.path == source.images.path
  }

  public func check(selection: InstanceSelection?) async {
    guard !installing else { return }
    checking = true
    message = nil
    offer = nil
    defer { if !Task.isCancelled { checking = false } }
    do {
      let result = try await source.check(selection: selection)
      if !Task.isCancelled { offer = result }
    } catch {
      if !Task.isCancelled { message = Self.explain(error) }
    }
  }

  // Keep the download alive when the library switches pages.
  @discardableResult
  public func install(
    settings: RuntimeConfiguration, use: @escaping @MainActor (URL, InstanceSelection) -> Void
  ) -> Task<Void, Never>? {
    guard !installing, !checking, let offer, offer.canInstall,
      settings.mode == .managed, settings.selection == offer.selection,
      settings.images == nil || manages(settings.images)
    else { return nil }
    message = nil
    step = "Checking the release"
    bytesDone = 0
    bytesTotal = 0
    let task = Task {
      defer {
        step = nil
        installation = nil
      }
      let (events, sink) = AsyncStream.makeStream(
        of: ImageProgress.self, bufferingPolicy: .bufferingNewest(1))
      async let result = source.install(offer, dataSizeGiB: settings.dataSizeGiB, progress: sink)
      for await event in events {
        step = Self.title(event.step)
        bytesDone = event.bytesDone
        bytesTotal = event.bytesTotal
      }
      do {
        let selection = try await result
        self.offer = nil
        use(source.images, selection)
      } catch {
        message = Self.explain(error)
        if let failure = error as? ImageStoreError, failure != .cancelled {
          self.offer = nil
        }
      }
    }
    installation = task
    return task
  }

  public func cancel() { installation?.cancel() }

  private static func title(_ step: ImageProgress.Step) -> String {
    switch step {
    case .manifest: "Checking the release"
    case .checkingSpace: "Checking free space"
    case .downloading: "Downloading Android"
    case .assembling: "Unpacking Android"
    case .verifying: "Checking the images"
    case .publishing: "Saving the images"
    case .complete: "Preparing the Android instance"
    }
  }

  static func explain(_ error: any Error) -> String {
    if error is CancellationError { return explain(ImageStoreError.cancelled) }
    if error is ImageSourceError {
      return "The copied images changed. Download Android again before starting it."
    }
    guard let failure = error as? ImageStoreError else {
      return "\(error.localizedDescription) Check the instance folder and try again."
    }
    switch failure {
    case .insecureURL:
      return "The download needs an HTTPS address. Check the image source or update Emulatte."
    case .download:
      return "The download failed. Check your connection and try again."
    case .tooLarge:
      return "The release information is too large. Check for a newer release."
    case .badSignature:
      return "Emulatte could not verify the signature. Update Emulatte and try again."
    case .badManifest:
      return "The image package is invalid. Check for a newer release."
    case .updateRequired(let version):
      return "Update Emulatte to version \(version) or later to use these images."
    case .downgrade:
      return "This Android release is too old. Check for a newer release."
    case .releaseChanged:
      return "The release changed. Check the new download size and try again."
    case .sequenceConflict(let sequence):
      return "Release \(sequence) has conflicting images. Wait for a newer release."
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
      return "Another image installation is running. Wait for it to finish and try again."
    case .untrustedRecord:
      return "Emulatte could not verify the installed release. Restore the image folder from a backup."
    case .publicationUnconfirmed:
      return "The disk could not confirm the new images. Check the disk and reinstall before use."
    case .storage:
      return "Emulatte could not save the images. Check disk space and folder permissions, then try again."
    case .cancelled:
      return "Setup stopped. Choose the download again to resume."
    }
  }
}
