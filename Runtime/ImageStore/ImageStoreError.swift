import Foundation

public enum ImageStoreError: LocalizedError, Equatable, Sendable {
  case insecureURL
  case download
  case tooLarge
  case badSignature
  case badManifest
  case updateRequired(String)
  case otherAndroidKey
  case belowMinimum(Int)
  case belowRollbackMinimum(Int)
  case downgrade
  case releaseChanged
  case sequenceConflict(Int)
  case damagedChunk
  case invalidXZ
  case decoderMemory
  case imageMismatch(String)
  case insufficientSpace(required: Int, available: Int)
  case busy
  case untrustedRecord
  case publicationUnconfirmed
  case destinationChanged
  case storage
  case diskFull
  case freeSpaceUnknown
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .insecureURL: "The image download needs a secure HTTPS address."
    case .download: "The image download failed. Check your connection and try again."
    case .tooLarge: "The image manifest or signature is too large."
    case .badSignature: "The image signature could not be verified."
    case .badManifest: "This image package is invalid or unsupported."
    case .updateRequired(let version): "Update the app to version \(version) or later to use these images."
    case .otherAndroidKey:
      "These Android images are for another version of the app. Update the app and try again."
    case .belowMinimum(let sequence):
      "This release is too old for the app, which needs sequence \(sequence) or later."
    case .belowRollbackMinimum(let index):
      "This release is too old for the app, which needs rollback index \(index) or later."
    case .downgrade: "The installed Android images are newer than this release."
    case .releaseChanged: "The server now offers different Android images. Check the release and try again."
    case .sequenceConflict(let sequence):
      "This release has the installed sequence \(sequence) but different image content. Choose a newer release."
    case .damagedChunk: "A downloaded part is incomplete or damaged."
    case .invalidXZ: "A downloaded part could not be unpacked safely."
    case .decoderMemory: "A downloaded part needs too much memory to unpack."
    case .imageMismatch(let name): "The unpacked \(name) failed its integrity check."
    case .insufficientSpace(let required, let available):
      "The images need \(required) bytes of free space. Only \(available) bytes are available."
    case .busy: "Another image installation is in progress."
    case .untrustedRecord:
      "The app could not confirm which Android images are installed. Install them again."
    case .publicationUnconfirmed:
      "The new images are in place, but the disk could not confirm the change. Check the disk and reinstall before use."
    case .destinationChanged:
      "The Android installation folder changed. Put the original folder back or move unrelated files out of it, then try again."
    case .storage: "The app could not read or save the Android images."
    case .diskFull:
      "There isn’t enough space available to save the Android system files. Free up space and try again."
    case .freeSpaceUnknown:
      "The app couldn’t check the available space on this Mac, so it didn’t download the Android system files. Try again. If this keeps happening, restart your Mac."
    case .cancelled: "The image installation was cancelled."
    }
  }
}
