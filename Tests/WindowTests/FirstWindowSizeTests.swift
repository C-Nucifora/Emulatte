#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import PlayerWindows

@Suite("The size of a first app window")
struct FirstWindowSizeTests {
  /// Visible heights: a 13 inch screen, a 27 inch 1440p one, the same on its side, and the height
  /// assumed without a screen.
  @Test(arguments: [
    (850.0, 383.0, 680.0), (1340, 599, 1064), (2490, 599, 1064), (800, 360, 640),
  ])
  func fitsTheScreen(visible: Double, width: Double, height: Double) {
    #expect(FirstWindowSize.on(visibleHeight: visible) == CGSize(width: width, height: height))
  }

  @Test(arguments: [200.0, 1329, 1330, 1331, 5000])
  func staysNarrowerThanATablet(visible: Double) {
    #expect(FirstWindowSize.on(visibleHeight: visible).width < 600)
  }
}
