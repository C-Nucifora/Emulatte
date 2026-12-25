/// Share one instance across the lab's windows. Becoming key alone cannot enable typing.
package struct VirtualWindowFocus: Sendable {
  /// The visible key window while the app is active and the coordinator accepts input.
  /// Set this to nil on focus loss, hide, pause, blank or disconnect, even between keys.
  package var active: VirtualWindowID? {
    didSet {
      if active != oldValue { clicked = false }
    }
  }

  private var clicked = false

  package init() {}

  /// Count an inside click only after the coordinator accepts the touch down.
  package mutating func click(in id: VirtualWindowID, insideContent: Bool) {
    guard active == id else { return }
    clicked = insideContent
  }

  package func canType(in id: VirtualWindowID) -> Bool {
    active == id && clicked
  }
}
