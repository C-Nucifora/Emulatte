// Adapted from Avo by the Avo contributors, Apache-2.0.
// Modified for APKInspector. See ThirdParty/AvoPackages for source and changes.

import Foundation

public enum PackageError: Error, Equatable, Sendable, LocalizedError {
  case notAZipArchive
  case malformed(String)
  case unsupportedCompression(UInt16)
  case encrypted
  case checksumMismatch(String)
  case entryTooLarge(String, UInt64)
  case tooLargeToInspect(String)
  case missingEntry(String)
  case unknownFormat
  case noBaseAPK
  case unselectedPart
  case io(String)

  public var errorDescription: String? {
    switch self {
    case .notAZipArchive:
      "The file is not a ZIP archive."
    case .malformed(let detail):
      "The package is invalid. \(detail)"
    case .unsupportedCompression(let method):
      "The package uses unsupported ZIP compression method \(method)."
    case .encrypted:
      "Encrypted packages are unsupported."
    case .checksumMismatch(let entry):
      "The checksum for \(entry) does not match the archive."
    case .entryTooLarge(let entry, let size):
      "\(entry) is too large to read into memory (\(size) bytes)."
    case .tooLargeToInspect(let detail):
      "The package is too large to inspect. \(detail)"
    case .missingEntry(let entry):
      "The package is missing \(entry)."
    case .unknownFormat:
      "Choose an APK, XAPK, APKM or APKS file."
    case .noBaseAPK:
      "The package has no base APK."
    case .unselectedPart:
      "This APK is outside the selected install set."
    case .io(let detail):
      "Could not read the package. \(detail)"
    }
  }
}
