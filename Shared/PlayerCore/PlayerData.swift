import AppLaunchers
import Foundation
import PlayerWindows

/// The app's storage boundaries. Paths selected in a panel or read from a
/// session, preferences, or an Android reply are never roots for removal.
package struct PlayerData: Sendable {
  let library: URL
  let launchers: URL
  let temporary: URL
  let support: URL

  init(home: URL, temporary: URL) {
    library = home.appending(path: "Library", directoryHint: .isDirectory)
    launchers = home.appending(path: "Applications/Emulatte", directoryHint: .isDirectory)
    support = library.appending(path: "Application Support/Emulatte", directoryHint: .isDirectory)
    self.temporary = temporary
  }

  package static let current = PlayerData(
    home: FileManager.default.homeDirectoryForCurrentUser,
    temporary: FileManager.default.temporaryDirectory)

  enum Support: String, CaseIterable {
    case images = "ImageStore"
    case testImages = "TestImageStore"
    case displays = "Displays"
    case recovered = "Recovered Settings"
    case session = "Session.json"
    case manager = "Manager.lock"
    case launchers = "Launchers.lock"

    func inFolder(_ support: URL) -> URL { support.appending(component: rawValue) }
  }

  static func displayLock(_ port: Int, in support: URL) -> URL {
    Support.displays.inFolder(support).appending(component: "\(port).lock")
  }

  /// Whoever changes a display has this lock until Android has seen the change.
  static func displayChanges(in support: URL) -> URL {
    Support.displays.inFolder(support).appending(component: "Changes.lock")
  }

  static func sessionPartial(_ url: URL, id: UUID = UUID()) -> URL {
    url.deletingLastPathComponent().appending(component: ".\(url.lastPathComponent).\(id.uuidString)")
  }

  /// One entry for each system-managed location keyed by a bundle identifier.
  enum Domain: String, CaseIterable {
    case preferences = "Preferences"
    case state = "Saved Application State"
    case cache = "Caches"

    var suffix: String {
      switch self {
      case .preferences: ".plist"
      case .state: ".savedState"
      case .cache: ""
      }
    }

    func folder(_ library: URL) -> URL { library.appending(component: rawValue) }

    func url(_ id: String, in library: URL) -> URL {
      folder(library).appending(component: id + suffix)
    }
  }

  var cache: URL { Domain.cache.url(PlayerPaths.identifier, in: library) }
  package var installers: URL { cache.appending(path: "GetApps", directoryHint: .isDirectory) }
  var gpu: URL { cache.appending(path: "GPU", directoryHint: .isDirectory) }
  var instances: URL { InstanceStore(support: support).root }
  var drafts: URL { WindowStateKeys.drafts(in: support) }
  var controls: URL { WindowStateKeys.controls(in: support) }
  func placement(_ id: String) -> URL { WindowStateKeys.placementFile(for: id, in: support) }

  static func launcherID(_ key: String) -> String? {
    guard key.utf8.count == 32,
      key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    return LauncherApp.bundleID(forKey: key)
  }

  static func isLauncherID(_ id: String) -> Bool {
    launcherID(String(id.suffix(32))) == id
  }

  enum Scratch: String, CaseIterable {
    case engine = "emulatte-engine-"
    case key = "emulatte-key-"
    case diagnostics = "emulatte-diagnostics-"

    func makeURL(in temporary: URL) -> URL {
      temporary.appending(component: rawValue + UUID().uuidString, directoryHint: .isDirectory)
    }

    func owns(_ name: String) -> Bool {
      name.hasPrefix(rawValue) && UUID(uuidString: String(name.dropFirst(rawValue.count))) != nil
    }
  }

  // Keep the short name for sockaddr_un. The prefix alone is not proof of ownership.
  static let runtimePrefix = "ap."
  var runtimeTemplate: URL { temporary.appending(component: Self.runtimePrefix + "XXXXXX") }
  static func isRuntimeName(_ name: String) -> Bool {
    name.hasPrefix(runtimePrefix) && name.utf8.count == runtimePrefix.utf8.count + 6
  }
  static func runtimeMarker(_ runtime: URL) -> URL {
    runtime.appending(component: ".emulatte-runtime")
  }
  package static func frameNames(_ runtime: URL) -> URL {
    runtime.appending(component: "FrameNames")
  }
}
