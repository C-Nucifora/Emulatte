import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

/// Records completed pointer gestures. Only the endpoints matter because a
/// macro can play one straight line per swipe.
package struct MacroRecorder {
  package private(set) var steps: [MacroStep] = []
  package private(set) var isFull = false
  package private(set) var shortenedHold = false
  private var press: (point: ControlPoint, time: Double)?
  private var lastRelease: Double?

  private let tapThreshold: Double

  /// Distance in Android display pixels below which a click counts as a tap.
  package init(tapThreshold: Double) {
    self.tapThreshold = tapThreshold
  }

  package mutating func begin(at point: ControlPoint, time: Double) {
    press = (point, time)
  }

  package mutating func end(at point: ControlPoint, time: Double, displaySize: CGSize) {
    guard let press, !isFull else { return }
    self.press = nil
    let end = ControlPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
    // Round once to hundredths, then split long pauses at the file format limit.
    var gap = max(0, ((press.time - (lastRelease ?? press.time)) * 100).rounded())
    let chunk = ControlLimits.waitDuration.upperBound * 100
    // Keep the pause and its gesture together or omit both.
    guard gap <= Double(ControlLimits.macroSteps - steps.count - 1) * chunk else {
      isFull = true
      return
    }
    while gap > 0 {
      steps.append(.wait(duration: min(gap, chunk) / 100))
      gap -= chunk
    }
    let range = ControlLimits.stepDuration
    let held = ((time - press.time) * 100).rounded() / 100
    if held > range.upperBound { shortenedHold = true }
    let duration = min(range.upperBound, max(range.lowerBound, held))
    let isTap: Bool
    if displaySize.width > 0 && displaySize.height > 0 {
      let dx = (end.x - press.point.x) * displaySize.width
      let dy = (end.y - press.point.y) * displaySize.height
      isTap = hypot(dx, dy) < tapThreshold
    } else {
      isTap = press.point == end
    }
    steps.append(
      isTap
        ? .tap(at: press.point, duration: duration)
        : .swipe(from: press.point, to: end, duration: duration))
    lastRelease = time
    isFull = steps.count == ControlLimits.macroSteps
  }

  /// An unfinished gesture has no release position. Keep only earlier steps.
  package mutating func stop() -> [MacroStep] {
    defer { self = MacroRecorder(tapThreshold: tapThreshold) }
    return steps
  }
}
