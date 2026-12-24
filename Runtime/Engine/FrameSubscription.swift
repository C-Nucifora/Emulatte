/// A subscription lasts for the lifetime of its socket.
public enum FrameSubscription: Equatable, Sendable {
  case all
  case displays(Set<Int>)

  public static let feature = "subscribe-displays"

  public static func requesting(_ displays: Set<Int>, features: Set<String>) -> Self {
    features.contains(feature) ? .displays(displays) : .all
  }

  func encoded() throws(EngineError) -> String {
    guard case .displays(let indices) = self else { return "subscribe" }
    if indices.isEmpty { return "subscribe none" }
    var line = "subscribe"
    for index in indices.sorted() {
      try EngineCommand.check(display: index)
      line += " \(index)"
    }
    return line
  }
}

/// Window identity stays the same when its engine display changes.
/// A hidden window and a closed window both withdraw their display.
public struct WindowSubscriptions<Window: Hashable & Sendable>: Sendable {
  private var visible: [Window: Int] = [:]
  public private(set) var displays: Set<Int> = []

  public init() {}

  /// Returns whether the frame connection needs replacing.
  public mutating func update(_ window: Window, showing index: Int?) -> Bool {
    visible[window] = index
    let next = Set(visible.values)
    guard next != displays else { return false }
    displays = next
    return true
  }
}
