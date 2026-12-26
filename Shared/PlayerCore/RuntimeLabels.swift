/// Labels shared by the Android Runtime page and the errors that lead back to it.
package struct RuntimeLabels: Sendable {
  package static let packaged = RuntimeLabels(development: false)
  package let development: Bool

  package init(development: Bool) { self.development = development }

  package static let page = "Android Runtime"
  package static let local = "Local engine"
  package static let choose = "Choose…"
  package static let download = "Download Android"
  package static let chooseFolder = "Choose Android Folder…"
  package static let builtIn = "Use Built-in"
  package static let software = "Use Software"
  package static let diagnostics = "Collect Diagnostics…"
  package static let accessibility = "Android accessibility"

  package var support: String { development ? "Engine" : "Android support" }
  package var verification: String { development ? "Android public key" : "Android verification" }
  package var graphics: String { development ? "GPU renderer" : "Graphics" }
  package var systemFiles: String { development ? "Android images" : "Android system files" }

  package static let report =
    "To report this, choose Help > \(diagnostics) in the library. Review the saved file before sharing it."

  package static let incomplete = "This copy of Emulatte is incomplete. Reinstall Emulatte."
  package static let cannotVerify = "Emulatte can’t verify Android. Reinstall Emulatte."
  static let localOnly = "Choose \(local) in \(page) to let Emulatte start Android on this Mac."
  static let needsSetup = "Open \(page) to set up Android on this Mac."

  func restore(_ row: String) -> String {
    "Click \(Self.builtIn) beside \(row) in \(Self.page)."
  }

  var chooseFiles: String {
    "In \(Self.page), click \(Self.choose) next to \(systemFiles) and select a folder with all eight Android system files."
  }
}
