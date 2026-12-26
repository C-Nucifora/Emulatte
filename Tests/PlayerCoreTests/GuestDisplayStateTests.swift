#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import PlayerCore

@Suite("Logical displays and panel coordinates")
struct GuestDisplayStateTests {
  private func display(_ id: Int, port: Int = 3, degrees: Int = 0) -> GuestDisplayState {
    let turned = degrees == 90 || degrees == 270
    return GuestDisplayState(
      id: id, port: port, width: turned ? 100 : 200, height: turned ? 200 : 100,
      rotation: degrees, density: 320)
  }

  @Test func usesOnlyTheCurrentUnambiguousMapping() {
    let primary = display(0, port: 0)
    let old = display(17)
    let replacement = display(29)
    let snapshots = [
      [primary, old], [primary], [primary, display(17, port: 4)], [display(0)],
      [old, replacement], [replacement, display(29, port: 5)], [primary, replacement],
    ]
    let ids = snapshots.map { GuestDisplayState.confirmed(on: 3, in: $0)?.id }
    #expect(ids == [17, nil, nil, nil, nil, nil, 29])
    #expect(GuestDisplayState.confirmed(on: 0, in: [primary, old]) == primary)
    #expect(GuestDisplayState.confirmed(on: 0, in: [display(17, port: 0)]) == nil)
  }

  @Test func matchesTheGuestCaretOnEveryRotation() {
    // The same rotated screen and rectangle as TextInputTest.java.
    let bounds = CGRect(x: 10, y: 20, width: 20, height: 40)
    for (degrees, expected) in [
      (0, bounds),
      (90, CGRect(x: 40, y: 10, width: 40, height: 20)),
      (180, CGRect(x: 170, y: 40, width: 20, height: 40)),
      (270, CGRect(x: 20, y: 170, width: 40, height: 20)),
    ] {
      let panel = display(17, degrees: degrees)
      #expect(panel.panelRect(bounds) == expected)
      let screen = CGRect(x: 0, y: 0, width: 200, height: 100)
      #expect(
        panel.panelRect(screen) == CGRect(x: 0, y: 0, width: panel.width, height: panel.height))
    }
    #expect(display(17, degrees: 45).panelRect(bounds) == nil)
  }
}
