#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation

extension JoystickControl {
  /// Use the largest radius that fits and move just far enough to clear each edge.
  func fitted(aspect: Double) -> JoystickControl {
    var stick = self
    stick.radius = min(radius, aspect / 2, 0.5)
    let x = stick.radius / aspect
    stick.center = ControlPoint(
      x: min(max(center.x, x), 1 - x),
      y: min(max(center.y, stick.radius), 1 - stick.radius))
    return stick
  }
}

/// Always fit from the original. A swipe's start and a pinch's center
/// determine what the gesture acts on, so only joysticks move.
package struct ControlFit: Sendable {
  package enum Adjustment: Sendable {
    case moved, smaller
  }

  package let control: Control
  package let adjustment: Adjustment?
  private let aspect: Double

  package init(_ original: Control, aspect: Double, displayed: CGSize = .zero) {
    self.aspect = aspect.isFinite && aspect > 0 ? aspect : 1
    guard case .joystick(let stick) = original.kind else {
      control = original
      adjustment = nil
      return
    }
    let fitted = stick.fitted(aspect: self.aspect)
    var result = original
    result.kind = .joystick(fitted)
    control = result
    // Only the notice depends on the game's size in Mac points. Even a
    // subpoint adjustment still applies to the drawing and every touch.
    let width = Double(displayed.width)
    let height = Double(displayed.height)
    let dx = fitted.center.x * width - stick.center.x * width
    let dy = fitted.center.y * height - stick.center.y * height
    if stick.radius * height - fitted.radius * height >= 1 {
      adjustment = .smaller
    } else if hypot(dx, dy) >= 1 {
      adjustment = .moved
    } else {
      adjustment = nil
    }
  }

  package var handles: [(ControlHandle, ControlPoint)] {
    control.storedHandles(aspect: aspect)
  }
}
