import CryptoKit
import Foundation

/// A validated package and activity pair.
struct LauncherIdentity {
  let package: String
  let activity: String
  /// Stable across runs, and safe as a file name or bundle identifier part.
  let key: String

  var bundleIdentifier: String { "org.local.emulatte.launcher.h\(key)" }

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

/// Turns an untrusted label into text that is safe to show and to use as a name.
enum LauncherName {
  private static let fallback = "Android App"
  /// APFS allows 255 bytes of UTF-8 in one name, and `.app` takes four.
  private static let maximumBytes = 251

  /// One line without control, direction-override or private-use characters.
  static func display(_ label: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in label.unicodeScalars {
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
    return isVisible(name) ? name : fallback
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
