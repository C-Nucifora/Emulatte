import Foundation
#if canImport(CryptoKit)
import CryptoKit

/// A validated package and activity pair in one Android.
struct LauncherIdentity {
  let package: String
  let activity: String
  /// Stable across runs, and safe as a file name or bundle identifier part.
  let key: String

  var bundleIdentifier: String { LauncherApp.bundleID(forKey: key) }

  /// Launchers from before they belonged to an instance have no owner.
  init(owner: LauncherOwner?, package: String, activity: String) throws(AppLauncherError) {
    let isPackage = Self.isDottedName(package) { scalar, isFirst in
      scalar.isASCII
        && (scalar.properties.isAlphabetic || (!isFirst && (scalar == "_" || "0"..."9" ~= scalar)))
    }
    guard isPackage else { throw .invalidPackage(package) }

    let full = LauncherApp.fullActivity(activity, package: package)
    let isClass = Self.isDottedName(full) { scalar, isFirst in
      scalar == "$" || scalar == "_"
        || (isFirst ? scalar.properties.isXIDStart : scalar.properties.isXIDContinue)
    }
    guard !activity.isEmpty, isClass else { throw .invalidActivity(activity) }

    self.package = package
    self.activity = full
    let parts = [owner?.text, package, full].compactMap { $0 }
    key = String(SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).hex.prefix(32))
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

/// The Android that a launcher opens. A launcher never moves to another one.
public enum LauncherOwner: Hashable, Sendable {
  case instance(UUID)
  /// An engine that somebody else started. It has no instance here.
  case attached

  public init?(_ text: String) {
    if text == "attached" {
      self = .attached
    } else if let id = UUID(uuidString: text) {
      self = .instance(id)
    } else {
      return nil
    }
  }

  /// The form that the launcher's `Info.plist` and identity use.
  public var text: String {
    switch self {
    case .instance(let id): id.uuidString
    case .attached: "attached"
    }
  }
}

/// Android compares component names literally. Swift strings can compare equal
/// even when their UTF-8 bytes (and therefore their launcher keys) differ.
public struct LauncherComponent: Hashable, Sendable {
  public let package: String
  public let activity: String

  public init(package: String, activity: String) {
    self.package = package
    self.activity = LauncherApp.fullActivity(activity, package: package)
  }

  public init?(id: String) {
    guard let slash = id.firstIndex(of: "/") else { return nil }
    self.init(package: String(id[..<slash]), activity: String(id[id.index(after: slash)...]))
  }

  /// The original format for window placement and the launcher ledger.
  public var text: String { package + "/" + activity }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.package.utf8.elementsEqual(rhs.package.utf8)
      && lhs.activity.utf8.elementsEqual(rhs.activity.utf8)
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(Array(package.utf8))
    hasher.combine(Array(activity.utf8))
  }
}

/// One Android activity to make a launcher for, as the guest describes it.
public struct LauncherApp: Hashable, Sendable {
  public static let stagingPrefix = ".staging-"

  public static func isStaging(_ name: String) -> Bool {
    name.hasPrefix(stagingPrefix)
      && UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil
  }

  public static func bundleID(forKey key: String) -> String { "org.local.emulatte.launcher.h\(key)" }

  public let owner: LauncherOwner
  public let component: LauncherComponent
  public var package: String { component.package }
  public var activity: String { component.activity }
  public let label: String
  public let category: Int
  public let versionName: String
  public let versionCode: Int64
  /// Whether a Mac app has the same name, so that this one has to say that it
  /// is the Android app.
  public var sharesMacName = false
  /// The name of this app's Android instance, for a launcher that has to tell
  /// itself apart from the same app in another instance.
  public var instanceName: String?

  /// Every string is untrusted. The launcher cleans what it shows and refuses
  /// a package or activity that Android itself would not accept.
  public init(
    owner: LauncherOwner, package: String, activity: String, label: String, category: Int = -1,
    versionName: String = "", versionCode: Int64 = 0
  ) {
    self.owner = owner
    component = LauncherComponent(package: package, activity: activity)
    self.label = label
    self.category = category
    self.versionName = versionName
    self.versionCode = versionCode
  }

  /// The manifest rule: `.Name` and `Name` are relative to the package.
  /// Compare, record and open activities in this form only.
  public static func fullActivity(_ activity: String, package: String) -> String {
    if activity.isEmpty { return activity }
    if activity.hasPrefix(".") { return package + activity }
    return activity.contains(".") ? activity : "\(package).\(activity)"
  }

  /// The name of an instance as a launcher shows it. `identifier` tells apart two
  /// instances that look the same, so the name gives way to it and not the
  /// other way round.
  public static func instanceName(_ name: String, identifier: String? = nil) -> String {
    let tail = identifier.map { " · " + $0 } ?? ""
    let room = LauncherName.maximumBytes - tail.utf8.count
    return (LauncherName.line(name, maximumBytes: room) ?? "Android") + tail
  }

  /// What macOS shows. The instance already sets it apart from a Mac app.
  var shownName: String {
    let name = LauncherName.display(label)
    if let instance = instanceName.flatMap(LauncherName.instance) { return "\(name) (\(instance))" }
    return sharesMacName ? LauncherName.android(name) : name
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
  static let maximumBytes = 251

  /// One line without control, direction-override or private-use characters.
  static func display(_ label: String) -> String {
    line(label, maximumBytes: maximumBytes) ?? fallback
  }

  /// What macOS shows for an app that shares its name with a Mac app.
  static func android(_ name: String) -> String { name + " (Android)" }

  /// Cleaning the result again changes nothing, so a rebuilt launcher agrees.
  static func instance(_ name: String) -> String? { line(name, maximumBytes: maximumBytes) }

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
