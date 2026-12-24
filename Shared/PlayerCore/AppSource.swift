import Darwin
import Foundation

/// An app that Emulatte can fetch from its publisher and check before installing.
public struct AppSource: Sendable {
  public let url: URL
  public let fileName: String
  /// SHA-256 of the publisher's APK signing certificate, in lowercase hex.
  public let certificateSHA256: String
  /// An older release is refused, even with the publisher's signature.
  public let minimumVersionCode: Int64
  /// The transfer stops before it saves more than this.
  public let maximumBytes: Int64

  /// F-Droid 2.0.3, read from the manifest of https://f-droid.org/F-Droid.apk on
  /// 24 December 2026. https://f-droid.org/api/v1/packages/org.fdroid.fdroid lists
  /// the same code as the suggested version. Raise it by hand, and never above
  /// the version that the first address serves, or every download is refused.
  static let fdroidMinimumVersionCode: Int64 = 2_000_053

  /// The official F-Droid client. The fingerprint is the "APK signing certificate
  /// fingerprint" listed for the F-Droid client app at
  /// https://f-droid.org/docs/Release_Channels_and_Signing_Keys/
  public static let fdroid = AppSource(
    url: URL(string: "https://f-droid.org/F-Droid.apk")!, fileName: "F-Droid.apk",
    certificateSHA256: "43238d512c1e5eb2d6569f4a3afbf5523418b82e0a3ed1552770abb9a9c9ccab",
    minimumVersionCode: fdroidMinimumVersionCode,
    // The file had 12,774,751 bytes on 24 December 2026.
    maximumBytes: 256 << 20)
}

public enum AppSourceError: LocalizedError, Equatable, Sendable {
  case noNetwork
  case noSecureConnection
  case server(Int)
  case downloadFailed(String)
  case notEnoughSpace
  case tooLarge
  case checkFailed(AppSourceCheckFailure)

  public var errorDescription: String? {
    switch self {
    case .noNetwork:
      "Couldn't reach f-droid.org. Check your internet connection and try again."
    case .noSecureConnection:
      "Couldn't make a secure connection to f-droid.org. Check your network and the date on this Mac."
    case .server(let status):
      "f-droid.org answered with error \(status). Try again later."
    case .downloadFailed(let reason):
      "The download failed. \(reason)"
    case .notEnoughSpace:
      "There isn't enough free space on this Mac to save F-Droid."
    case .tooLarge:
      "f-droid.org sent a file that is much too large to be F-Droid, so Emulatte stopped the download."
    case .checkFailed(let failure):
      "The downloaded file failed its security check, so Emulatte did not open it. \(failure.reason)"
    }
  }

  /// Puts a transport or file system error into words the user can act on.
  static func explaining(_ error: any Error) -> any Error {
    if error is AppSourceError || error is PlayerError { return error }
    var cause: NSError? = error as NSError
    while let current = cause {
      let full =
        switch current.domain {
        case NSPOSIXErrorDomain: current.code == Int(ENOSPC) || current.code == Int(EDQUOT)
        case NSCocoaErrorDomain: current.code == NSFileWriteOutOfSpaceError
        // URLSession reports a full disk as a file it could not create or write.
        case NSURLErrorDomain:
          current.code == NSURLErrorCannotCreateFile || current.code == NSURLErrorCannotWriteToFile
        default: false
        }
      if full { return AppSourceError.notEnoughSpace }
      cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    switch (error as? URLError)?.code ?? .unknown {
    case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
      .dnsLookupFailed, .timedOut, .dataNotAllowed, .internationalRoamingOff:
      return AppSourceError.noNetwork
    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
      .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
      return AppSourceError.noSecureConnection
    default:
      return AppSourceError.downloadFailed(error.localizedDescription)
    }
  }
}

/// Only older guests need the package name guess.
public enum AppSourceLibrary {
  /// Apps in the Android images that don't use the `com.android.` prefix.
  private static let builtIn: Set<String> = [
    "org.chromium.webview_shell",  // AOSP's browser
    "org.local.emulatte.guest",
    "com.google.android.gms",  // microG in the image variant that has it
  ]

  public static func hasAddedApp(_ apps: [GuestApp]) -> Bool {
    apps.contains { app in
      if let system = app.system { return !system }
      return !app.package.hasPrefix("com.android.") && !builtIn.contains(app.package)
    }
  }
}
