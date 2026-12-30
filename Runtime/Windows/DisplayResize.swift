import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

package struct DisplayMode: Equatable {
  package let width: Int
  package let height: Int
  package let rate: Int

  package init(points: CGSize, scale: CGFloat, rate: Int) {
    // The engine accepts 64...8192 pixels on each axis and 24...240 Hz.
    // Clamp before converting. During a screen change the scaled size can
    // exceed what Int can represent, or there may be no usable size yet.
    func pixels(_ length: CGFloat) -> Int {
      let value = length * scale
      guard value > 0 else { return 64 }
      return Int(min(8192, max(64, value.rounded())))
    }
    width = pixels(points.width)
    height = pixels(points.height)
    self.rate = max(24, min(240, rate))
  }
}

/// AppKit can report both screen and backing changes during the same drag
/// or Space transition. Only the settled content size goes to Android.
package struct DisplayResize {
  package enum Phase { case windowed, entering, fullScreen, exiting }
  package var phase = Phase.windowed {
    didSet { if phase != oldValue { stopSettling() } }
  }
  package var live = false {
    didSet { if live != oldValue { stopSettling() } }
  }
  package private(set) var last: DisplayMode?

  /// How long the frame must hold still outside a live resize before Android gets
  /// its size. Zoom and window tiling can animate the frame in steps of about 17 ms
  /// at 60 Hz, so this rides out several late steps and still feels immediate.
  package static let settleDelay = Duration.milliseconds(120)
  private var step = 0
  private var settling = false

  package init() {}

  /// Holds requests back until `settle` receives the token of the newest step.
  package mutating func beginStep() -> Int {
    step += 1
    settling = true
    return step
  }

  /// Call `settleDelay` after the step. False if a later change replaced it.
  package mutating func settle(_ token: Int) -> Bool {
    guard settling, token == step else { return false }
    settling = false
    return true
  }

  /// The current frame is final, so the next request goes out at once.
  package mutating func stopSettling() { settling = false }

  package var canSaveFrame: Bool { phase == .windowed && !live }

  /// The window can settle before the new panel's first frame is on screen.
  package func canRotate(_ mode: DisplayMode, drawn: CGSize) -> Bool {
    canSaveFrame && !settling && last == mode && mode.width != mode.height
      && drawn == CGSize(width: mode.width, height: mode.height)
  }

  package mutating func request(_ mode: DisplayMode) -> DisplayMode? {
    guard !live, !settling, phase == .windowed || phase == .fullScreen, last != mode
    else { return nil }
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
  package mutating func takeTurn(
    mode: DisplayMode, resize: DisplayResize, canFitWindow: () -> Bool = { true }
  ) -> Bool {
    guard !resize.live, resize.phase == .windowed || resize.phase == .fullScreen,
      let pending
    else { return false }
    self.pending = nil
    guard mode.width != mode.height, pending.width == CGFloat(mode.width),
      pending.height == CGFloat(mode.height)
    else { return false }
    // A screen change can temporarily leave no room for the turned frame.
    // Only wait for Android to turn back if we followed it in the first place.
    guard resize.phase == .fullScreen || canFitWindow() else {
      self.pending = pending
      return false
    }
    awaitingReset = true
    if resize.phase == .fullScreen { fullScreenLandscape = mode.width < mode.height }
    return true
  }

  package mutating func exitFullScreen() {
    fullScreenLandscape = nil
  }
}

/// The display watch can confirm a write or lose the panel before the call returns.
package struct DisplayDensity {
  package private(set) var pending: Int?

  package init() {}

  package mutating func observe(_ dpi: Int?) {
    if dpi == nil || dpi == pending { pending = nil }
  }

  package mutating func request(_ target: Int, reported: Int?) -> Bool {
    guard (pending ?? reported) != target else { return false }
    pending = target
    return true
  }

  /// Recheck the latest report if the watch cleared the request or the target changed.
  /// A refusal of the current request waits for the next user or display change.
  package mutating func finish(wanted: Int, failed: Bool) -> Bool {
    let recheck = pending != wanted
    if failed { pending = nil }
    return recheck
  }
}

package struct InterfaceSize: RawRepresentable, Codable, Equatable, Sendable {
  // Match the guest's Arguments.density bounds. The Mac adds no further limit.
  package static let dpiRange = 72...640
  package static let smaller = InterfaceSize("Smaller", dpi: 140)
  package static let standard = InterfaceSize("Default", dpi: 160)
  package static let larger = InterfaceSize("Larger", dpi: 180)
  package static let presets = [smaller, standard, larger]

  private let preset: String?
  private let dpi: Int

  private init(_ preset: String, dpi: Int) {
    self.preset = preset
    self.dpi = dpi
  }

  package init?(dpi text: String) {
    guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
      Self.dpiRange.contains(value) else { return nil }
    preset = nil
    dpi = value
  }

  // Keep the original preset strings in saved placements.
  package var rawValue: String { preset ?? String(dpi) }

  package init?(rawValue: String) {
    if let size = Self.presets.first(where: { $0.rawValue == rawValue }) {
      self = size
    } else {
      self.init(dpi: rawValue)
    }
  }

  package var isCustom: Bool { preset == nil }
  package var customTitle: String { isCustom ? "Custom… (\(dpi) dpi)" : "Custom…" }

  // Keep the saved choice for retries. Only check it once Android reports its DPI.
  package func confirmed(reportedDPI: Int?, scale: CGFloat) -> InterfaceSize? {
    reportedDPI == density(scale: scale) ? self : nil
  }

  package func density(scale: CGFloat) -> Int {
    isCustom ? dpi : Int((CGFloat(dpi) * scale).rounded())
  }
}
