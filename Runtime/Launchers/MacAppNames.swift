import CoreServices
import Foundation

/// The names of the Mac apps on this Mac, as the Finder and Spotlight show them.
///
/// Launch Services has no public list of the apps it knows. This walks the
/// folders that macOS keeps apps in, and asks Spotlight about all other places.
/// It takes a moment, so keep it off the main thread.
public struct MacAppNames: Sendable {
  public static let none = MacAppNames([])

  /// How long to look. It normally takes a moment, but a Mac can have thousands of
  /// apps, and a network volume may not answer. New launchers and icons wait for it.
  public static let limit = Duration.seconds(5)

  private let names: Set<String>
  /// Whether the search ended in time. If not, a name that isn't here is unknown and
  /// may well be taken.
  public let isComplete: Bool

  public init(_ shown: some Sequence<String>, isComplete: Bool = true) {
    names = Set(shown.map(Self.comparable))
    self.isComplete = isComplete
  }

  /// Whether a Mac app is known to have this label, whatever the case and width
  /// of its letters. False decides nothing: a launcher keeps the name it has, with
  /// or without a suffix, and is compared again with the next search.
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

  private static let scan = NameScan()

  /// Every app but Emulatte's own launchers, which are in `launchers`. Blocks this
  /// thread for up to `limit`, and returns early once `isWanted` is false.
  public static func installed(
    launchers: URL, isWanted: () -> Bool = { true }
  ) -> MacAppNames {
    let found = scan.names(within: limit, isWanted: isWanted) { add in
      // The Mac's own disk comes first. The others can be on a network volume.
      let folders =
        [
          "/Applications", "/System/Applications", "/System/Library/CoreServices",
          // Safari's real place.
          "/System/Cryptexes/App/System/Applications",
        ].map { URL(filePath: $0, directoryHint: .isDirectory) }
        + FileManager.default.urls(for: .allApplicationsDirectory, in: .allDomainsMask)
      var seen: Set<URL> = []
      let places = folders.map(\.standardizedFileURL).filter { seen.insert($0).inserted }
      search(places, launchers: launchers, add)
      spotlight(launchers: launchers, add)
    }
    return MacAppNames(found.names, isComplete: found.isComplete)
  }

  /// Apps sit at the top of these folders or in a maker's folder. Deeper folders
  /// hold other files, sometimes a great many.
  private static let depth = 3

  static func search(_ folders: [URL], launchers: URL, _ add: (String) -> Void) {
    let keys: [URLResourceKey] = [.localizedNameKey]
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
        add(shown ?? url.lastPathComponent)
      }
    }
  }

  private static func spotlight(launchers: URL, _ add: (String) -> Void) {
    let wanted = "kMDItemContentTypeTree == 'com.apple.application-bundle'" as CFString
    guard let query = MDQueryCreate(nil, wanted, nil, nil),
      MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue))
    else { return }
    for index in 0..<MDQueryGetResultCount(query) {
      guard let result = MDQueryGetResultAtIndex(query, index) else { continue }
      let item = Unmanaged<MDItem>.fromOpaque(result).takeUnretainedValue()
      guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String,
        isMacApp(path, launchers: launchers),
        let name = MDItemCopyAttribute(item, kMDItemDisplayName) as? String
      else { continue }
      add(name)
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
