import Foundation

package struct DisplayMode: Equatable {
  package let width: Int
  package let height: Int
  package let rate: Int

  package init(points: CGSize, scale: CGFloat, rate: Int) {
    // The engine accepts 64...8192 pixels on each axis and 24...240 Hz.
    width = max(64, min(8192, Int((points.width * scale).rounded())))
    height = max(64, min(8192, Int((points.height * scale).rounded())))
    self.rate = max(24, min(240, rate))
  }
}

/// AppKit can report both screen and backing changes during the same drag
/// or Space transition. Only the settled content size goes to Android.
package struct DisplayResize {
  package enum Phase { case windowed, entering, fullScreen, exiting }
  package var phase = Phase.windowed
  package var live = false
  private var last: DisplayMode?

  package init() {}

  package var canSaveFrame: Bool { phase == .windowed && !live }

  package mutating func request(_ mode: DisplayMode) -> DisplayMode? {
    guard !live, phase == .windowed || phase == .fullScreen, last != mode else { return nil }
    last = mode
    return mode
  }
}
