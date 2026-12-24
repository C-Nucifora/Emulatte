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
  package private(set) var last: DisplayMode?

  package init() {}

  package var canSaveFrame: Bool { phase == .windowed && !live }

  package mutating func request(_ mode: DisplayMode) -> DisplayMode? {
    guard !live, phase == .windowed || phase == .fullScreen, last != mode else { return nil }
    last = mode
    return mode
  }
}

/// Android can report a new mode before it finishes rotating the content.
/// Only another upright or half-turn report can start a new turn.
package struct DisplayRotation {
  private var awaitingReset = false
  private var pending: CGSize?
  package private(set) var fullScreenLandscape: Bool?

  package init() {}

  package mutating func observe(degrees: Int, pixels: CGSize, requested: DisplayMode) {
    guard pixels.width == CGFloat(requested.width), pixels.height == CGFloat(requested.height)
    else { return }
    switch degrees {
    case 0, 180:
      awaitingReset = false
      pending = nil
    case 90, 270:
      if !awaitingReset { pending = pixels }
    default: break
    }
  }

  /// A live resize or Space transition can finish after the report arrives.
  /// If the mode changed, wait for Android to report the new one.
  package mutating func takeTurn(mode: DisplayMode, resize: DisplayResize) -> Bool {
    guard !resize.live, resize.phase == .windowed || resize.phase == .fullScreen,
      let pending
    else { return false }
    self.pending = nil
    guard mode.width != mode.height, pending.width == CGFloat(mode.width),
      pending.height == CGFloat(mode.height)
    else { return false }
    awaitingReset = true
    if resize.phase == .fullScreen { fullScreenLandscape = mode.width < mode.height }
    return true
  }

  package mutating func exitFullScreen() {
    fullScreenLandscape = nil
  }
}

package enum InterfaceSize: String, Codable, CaseIterable, Sendable {
  case smaller = "Smaller"
  case standard = "Default"
  case larger = "Larger"

  package func density(scale: CGFloat) -> Int {
    let factor: CGFloat = switch self {
    case .smaller: 0.875
    case .standard: 1
    case .larger: 1.125
    }
    return Int((160 * scale * factor).rounded())
  }
}
