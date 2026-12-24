import Foundation

/// File names in the style of macOS captures, with the app's name in front:
/// `Maps Screenshot 2026-03-01 at 14.05.09.png`.
///
/// macOS localizes its own names. These are always English with a 24 hour
/// clock, so they sort by time.
public enum CaptureName {
  /// APFS allows 255 bytes in a file name. The app name is cut short of that
  /// by enough to leave room for the date, a collision number and the suffix.
  static let maximumAppNameBytes = 180

  public static func screenshot(
    appName: String, date: Date = Date(), timeZone: TimeZone = .current
  ) -> String {
    name(appName, "Screenshot", date, timeZone)
  }

  public static func recording(
    appName: String, date: Date = Date(), timeZone: TimeZone = .current
  ) -> String {
    name(appName, "Screen Recording", date, timeZone)
  }

  /// A URL in `folder` for a new recording that no file has yet. A second one
  /// in the same second gets ` (2)`, as on macOS.
  public static func recordingURL(
    in folder: URL, appName: String, date: Date = Date(), timeZone: TimeZone = .current
  ) -> URL {
    let name = recording(appName: appName, date: date, timeZone: timeZone)
    var number = 1
    var url = candidate(in: folder, name: name, extension: "mp4", number: number)
    while FileManager.default.fileExists(atPath: url.path) {
      number += 1
      url = candidate(in: folder, name: name, extension: "mp4", number: number)
    }
    return url
  }

  static func candidate(
    in folder: URL, name: String, extension suffix: String, number: Int
  ) -> URL {
    let numbered = number == 1 ? name : "\(name) (\(number))"
    return folder.appendingPathComponent("\(numbered).\(suffix)", isDirectory: false)
  }

  private static func name(
    _ appName: String, _ kind: String, _ date: Date, _ timeZone: TimeZone
  ) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
    let stamp = "\(kind) \(formatter.string(from: date))"

    // A slash separates folders, Finder shows a colon as one, and a leading
    // dot hides the file.
    var app = String(
      appName.map { "/:".contains($0) || $0.isNewline || $0 == "\0" ? "-" : $0 }
        .drop { $0 == "." || $0.isWhitespace })
    while app.utf8.count > maximumAppNameBytes { app.removeLast() }
    app = app.trimmingCharacters(in: .whitespaces)
    return app.isEmpty ? stamp : "\(app) \(stamp)"
  }
}
