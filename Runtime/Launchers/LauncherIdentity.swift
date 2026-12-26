import Foundation
#if canImport(CryptoKit)
import CryptoKit

/// A validated package and activity pair.
struct LauncherIdentity {
  let package: String
  let activity: String
  /// Stable across runs, and safe as a file name or bundle identifier part.
  let key: String

  var bundleIdentifier: String { LauncherApp.bundleID(forKey: key) }

  init(package: String, activity: String) throws(AppLauncherError) {
    let isPackage = Self.isDottedName(package) { scalar, isFirst in
      scalar.isASCII
        && (scalar.properties.isAlphabetic || (!isFirst && (scalar == "_" || "0"..."9" ~= scalar)))
    }
    guard isPackage else { throw .invalidPackage(package) }

    // The manifest rule: `.Name` and `Name` are relative to the package.
    var full = activity
    if activity.hasPrefix(".") {
      full = package + activity
    } else if !activity.contains(".") {
      full = "\(package).\(activity)"
    }
    let isClass = Self.isDottedName(full) { scalar, isFirst in
      scalar == "$" || scalar == "_"
        || (isFirst ? scalar.properties.isXIDStart : scalar.properties.isXIDContinue)
    }
    guard !activity.isEmpty, isClass else { throw .invalidActivity(activity) }

    self.package = package
    self.activity = full
    key = String(SHA256.hash(data: Data("\(package)\0\(full)".utf8)).hex.prefix(32))
  }

  private static func isDottedName(
    _ name: String, allows: (Unicode.Scalar, _ isFirst: Bool) -> Bool
  ) -> Bool {
    name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
      guard let first = part.unicodeScalars.first, allows(first, true) else { return false }
      return part.unicodeScalars.dropFirst().allSatisfy { allows($0, false) }
    }
  }
}
#endif

/// One Android activity to make a launcher for, as the guest describes it.
public struct LauncherApp: Hashable, Sendable {
  public static let stagingPrefix = ".staging-"

  public static func isStaging(_ name: String) -> Bool {
    name.hasPrefix(stagingPrefix)
      && UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil
  }

  public static func bundleID(forKey key: String) -> String { "org.local.emulatte.launcher.h\(key)" }

  public let package: String
  public let activity: String
  public let label: String
  public let category: Int
  public let versionName: String
  public let versionCode: Int64
  /// Whether a Mac app has the same name, so that this one has to say that it
  /// is the Android app.
  public var sharesMacName = false

  /// Every string is untrusted. The launcher cleans what it shows and refuses
  /// a package or activity that Android itself would not accept.
  public init(
    package: String, activity: String, label: String, category: Int = -1,
    versionName: String = "", versionCode: Int64 = 0
  ) {
    self.package = package
    self.activity = activity
    self.label = label
    self.category = category
    self.versionName = versionName
    self.versionCode = versionCode
  }

  /// The version to show people. Android lets an app leave its name out.
  public var displayVersion: String {
    LauncherName.line(versionName, maximumBytes: 64) ?? String(max(versionCode, 1))
  }
}

/// Turns an untrusted label into text that is safe to show and to use as a name.
enum LauncherName {
  private static let fallback = "Android App"
  /// APFS allows 255 bytes of UTF-8 in one name, and `.app` takes four.
  private static let maximumBytes = 251

  /// One line without control, direction-override or private-use characters.
  static func display(_ label: String) -> String {
    line(label, maximumBytes: maximumBytes) ?? fallback
  }

  /// What macOS shows for an app that shares its name with a Mac app.
  static func android(_ name: String) -> String { name + " (Android)" }

  /// Returns nil if the text has nothing to see in it.
  static func line(_ text: String, maximumBytes: Int) -> String? {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      switch scalar.properties.generalCategory {
      case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
        scalars.append(" ")
      // The two joiners are part of ordinary spelling and emoji.
      case .format where scalar != "\u{200C}" && scalar != "\u{200D}":
        continue
      case .privateUse, .surrogate, .unassigned:
        continue
      default:
        scalars.append(scalar)
      }
    }
    var name = ""
    var bytes = 0
    for character in String(scalars).split(separator: " ").joined(separator: " ") {
      bytes += character.utf8.count
      if bytes > maximumBytes { break }
      name.append(character)
    }
    name = name.trimmingCharacters(in: .whitespaces)
    return isVisible(name) ? name : nil
  }

  /// The bundle's file name for a display name: no separators, never hidden.
  static func file(_ name: String) -> String {
    // A combining mark can make a separator part of a larger Character.
    var scalars = String.UnicodeScalarView()
    for scalar in name.unicodeScalars.drop(while: { $0 == "." || $0 == " " }) {
      scalars.append(scalar == "/" || scalar == ":" ? "-" : scalar)
    }
    let safe = String(scalars)
    return (isVisible(safe) ? safe : fallback) + ".app"
  }

  private static func isVisible(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in
      let properties = scalar.properties
      switch properties.generalCategory {
      case .spaceSeparator, .nonspacingMark, .spacingMark, .enclosingMark: return false
      default: return !properties.isDefaultIgnorableCodePoint
      }
    }
  }
}
