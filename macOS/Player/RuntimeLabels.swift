import PlayerCore

/// The page and errors from menu or Dock starts must name the same controls.
extension RuntimeLabels {
  static let current = RuntimeLabels(development: SystemSignatures().isDevelopmentBuild)

  static func number(_ value: Int) -> String { String(value) }

  static func footprint(_ bytes: UInt64) -> String {
    "Android using \(number(Int(bytes >> 20))) \(memoryUnit)"
  }

  var graphicsFailure: String {
    "Android graphics stopped working. Click \(Self.software) next to \(graphics) in \(Self.page)."
  }

  var missingFolder: String {
    "To start fresh, click \(Self.choose) next to \(systemFiles) in \(Self.page) and select the folder."
  }

  enum Field: CaseIterable {
    case newDisk, cpus, memory, displayWidth, displayHeight, refreshRate
  }

  func label(_ field: Field) -> String {
    switch field {
    case .newDisk: development ? "New data disk" : "Storage for apps and data"
    case .cpus: Self.cpus
    case .memory: Self.memory
    case .displayWidth: "System display width"
    case .displayHeight: "System display height"
    case .refreshRate: "Refresh rate"
    }
  }

  func invalidNumber(_ field: Field) -> String {
    "Enter a positive whole number for \(label(field))."
  }
}
