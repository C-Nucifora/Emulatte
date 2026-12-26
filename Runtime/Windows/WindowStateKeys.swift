import Foundation

/// Each launcher has its own defaults. Activities of the same package share a
/// controls file and a draft. Keep the existing names together so a second
/// Android instance can choose its own scope here.
package enum WindowStateKeys {
  package static let usesGameControls = "usesGameControls"
  package static let legacyBindings = "touchBindings"
  package static let showsFrameRates = "showsFrameRates"

  package static func placement(for appID: String) -> String { "Display." + appID }
  package static func legacyFrame(for bundleID: String) -> String { "Display-" + bundleID }

  /// The launcher bundle ID already identifies the package and activity.
  package static func placementFile(for bundleID: String, in support: URL) -> URL {
    support.appending(component: "Window-\(bundleID).json")
  }

  package static func controls(in support: URL) -> URL {
    support.appending(path: "Controls", directoryHint: .isDirectory)
  }

  package static func drafts(in support: URL) -> URL {
    controls(in: support).appending(path: "Drafts", directoryHint: .isDirectory)
  }
}
