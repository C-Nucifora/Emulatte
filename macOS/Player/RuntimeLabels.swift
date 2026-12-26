import PlayerCore

/// The page and errors from menu or Dock starts must name the same controls.
struct RuntimeLabels: Sendable {
  static let current = RuntimeLabels(development: SystemSignatures().isDevelopmentBuild)

  let development: Bool
  var graphics: String { development ? "GPU renderer" : "Graphics" }
  var systemFiles: String { development ? "Android images" : "Android system files" }

  var graphicsFailure: String {
    "Click Use Software next to \(graphics) in Android Runtime."
  }

  var missingFolder: String {
    "To start fresh, click Choose… next to \(systemFiles) in Android Runtime and select the folder."
  }

  enum Field: CaseIterable {
    case newDisk, cpus, memory, displayWidth, displayHeight, refreshRate
  }

  func label(_ field: Field) -> String {
    switch field {
    case .newDisk: development ? "New data disk" : "Storage for apps and data"
    case .cpus: "Virtual CPUs"
    case .memory: "Memory"
    case .displayWidth: "System display width"
    case .displayHeight: "System display height"
    case .refreshRate: "Refresh rate"
    }
  }

  func invalidNumber(_ field: Field) -> String {
    "Enter a positive whole number for \(label(field))."
  }
}
