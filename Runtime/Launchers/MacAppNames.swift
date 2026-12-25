import CoreServices
import Foundation

/// The names of the Mac apps on this Mac, as the Finder and Spotlight show them.
///
/// Launch Services has no public list of the apps it knows. This walks the
/// folders that macOS keeps apps in, and asks Spotlight about all other places.
/// It takes a moment, so keep it off the main thread.
public struct MacAppNames: Sendable {
  public static let none = MacAppNames([])

  private let names: Set<String>

  public init(_ shown: some Sequence<String>) { names = Set(shown.map(Self.comparable)) }

  /// Whether a Mac app already has this label, whatever the case and width of
  /// its letters.
  public func contains(_ label: String) -> Bool {
    names.contains(Self.comparable(LauncherName.display(label)))
  }

  private static func comparable(_ name: String) -> String {
    let folded = name.precomposedStringWithCanonicalMapping
      .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
      .trimmingCharacters(in: .whitespaces)
    // The Finder can be set to show every extension.
    return folded.hasSuffix(".app") ? String(folded.dropLast(4)) : folded
  }

  /// Every app but Emulatte's own launchers, which are in `launchers`.
  public static func installed(launchers: URL) -> MacAppNames {
    let folders =
      FileManager.default.urls(for: .allApplicationsDirectory, in: .allDomainsMask)
      + [
        "/Applications", "/System/Applications", "/System/Library/CoreServices",
        // Safari's real place.
        "/System/Cryptexes/App/System/Applications",
      ].map { URL(filePath: $0, directoryHint: .isDirectory) }
    return MacAppNames(
      shown(in: Set(folders.map(\.standardizedFileURL)), launchers: launchers)
        + spotlight(launchers: launchers))
  }

  /// Apps sit at the top of these folders or in a maker's folder. Deeper folders
  /// hold other files, sometimes a great many.
  private static let depth = 3

  static func shown(in folders: Set<URL>, launchers: URL) -> [String] {
    let keys: [URLResourceKey] = [.localizedNameKey]
    var names: [String] = []
    for folder in folders {
      let files = FileManager.default.enumerator(
        at: folder, includingPropertiesForKeys: keys,
        options: [.skipsPackageDescendants, .skipsHiddenFiles])
      while let url = files?.nextObject() as? URL {
        if files?.level == depth { files?.skipDescendants() }
        guard url.pathExtension.lowercased() == "app", isMacApp(url.path, launchers: launchers)
        else { continue }
        // The file's own name counts too, in case nothing better can be read.
        let shown = try? url.resourceValues(forKeys: Set(keys)).localizedName
        names.append(shown ?? url.lastPathComponent)
      }
    }
    return names
  }

  private static func spotlight(launchers: URL) -> [String] {
    let wanted = "kMDItemContentTypeTree == 'com.apple.application-bundle'" as CFString
    guard let query = MDQueryCreate(nil, wanted, nil, nil),
      MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue))
    else { return [] }
    return (0..<MDQueryGetResultCount(query)).compactMap { index in
      guard let result = MDQueryGetResultAtIndex(query, index) else { return nil }
      let item = Unmanaged<MDItem>.fromOpaque(result).takeUnretainedValue()
      guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String,
        isMacApp(path, launchers: launchers)
      else { return nil }
      return MDItemCopyAttribute(item, kMDItemDisplayName) as? String
    }
  }

  /// Leaves out the launchers, programs inside other apps, helpers that macOS
  /// keeps to itself, simulated iPhone apps and anything in the Trash. Nobody
  /// finds those by name.
  ///
  /// A launcher taken for a Mac app would clash with itself and keep a suffix it
  /// never needed. So it is known by its place, even when damaged, and by its
  /// program, wherever it was moved or whichever copy of Emulatte made it.
  static func isMacApp(_ path: String, launchers: URL) -> Bool {
    let parents = path.split(separator: "/").dropLast()
    return !path.hasPrefix(launchers.path + "/")
      && !parents.contains { $0.hasSuffix(".app") || $0 == ".Trash" || $0 == ".Trashes" }
      && !path.contains("/Library/Developer/") && !isHelper(path)
      && !FileManager.default.fileExists(atPath: path + "/" + LauncherBundle.executable)
  }

  /// Programs macOS runs by itself, except the few that people open.
  private static func isHelper(_ path: String) -> Bool {
    let services = "/System/Library/CoreServices/"
    return path != services + "Finder.app" && !path.hasPrefix(services + "Applications/")
      && ["/System/Library/", "/Library/", "/usr/"].contains { path.hasPrefix($0) }
  }
}

extension LauncherApp {
  public func compared(with mac: MacAppNames) -> LauncherApp {
    var app = self
    app.sharesMacName = mac.contains(label)
    return app
  }
}
