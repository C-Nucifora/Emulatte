import Foundation

/// A temporary placement for one picture. Always start from the original
/// control so returning to an earlier shape restores its exact coordinates.
package struct ControlFit: Sendable {
  package enum Adjustment: Sendable {
    case moved, smaller
  }

  package let control: Control
  package let adjustment: Adjustment?
  let aspect: Double

  package init(_ original: Control, aspect: Double) {
    let aspect = aspect.isFinite && aspect > 0 ? aspect : 1
    self.aspect = aspect
    var result = original
    var adjustment: Adjustment?

    func circle(_ center: inout ControlPoint, _ radius: inout Double) {
      let fitted = min(radius, aspect / 2, 0.5)
      let x = fitted / aspect
      let position = ControlPoint(
        x: min(max(center.x, x), 1 - x),
        y: min(max(center.y, fitted), 1 - fitted))
      if fitted < radius {
        adjustment = .smaller
      } else if position != center {
        adjustment = .moved
      }
      center = position
      radius = fitted
    }

    switch original.kind {
    case .joystick(var body):
      circle(&body.center, &body.radius)
      result.kind = .joystick(body)
    case .pinchRotate(var body):
      circle(&body.center, &body.radius)
      result.kind = .pinchRotate(body)
    case .swipe(var body):
      // A stroke fits if its projections fit on both axes. Translate the
      // whole stroke by restricting the start to positions with room to end.
      let direction = body.direction
      var distance = body.distance
      if direction.x != 0 { distance = min(distance, aspect / abs(direction.x)) }
      if direction.y != 0 { distance = min(distance, 1 / abs(direction.y)) }
      func start(_ value: Double, delta: Double) -> Double {
        let delta = min(1, max(-1, delta))
        return min(max(value, max(0, -delta)), min(1, 1 - delta))
      }
      let from = ControlPoint(
        x: start(body.from.x, delta: direction.x * distance / aspect),
        y: start(body.from.y, delta: direction.y * distance))
      if distance < body.distance {
        adjustment = .smaller
      } else if from != body.from {
        adjustment = .moved
      }
      body.distance = distance
      body.from = from
      result.kind = .swipe(body)
    case .tap, .toggle, .turbo, .mouseLook, .fire, .macro, .tilt, .shake:
      break
    }
    control = result
    self.adjustment = adjustment
  }

  package var handles: [(ControlHandle, ControlPoint)] {
    control.storedHandles(aspect: aspect)
  }
}

extension SwipeControl {
  fileprivate var direction: ControlPoint {
    // Keep axis-aligned strokes exactly parallel to an edge.
    let radians = angle * .pi / 180
    return ControlPoint(
      x: abs(angle).truncatingRemainder(dividingBy: 180) == 90 ? 0 : cos(radians),
      y: angle.truncatingRemainder(dividingBy: 180) == 0 ? 0 : sin(radians))
  }

  func end(aspect: Double) -> ControlPoint {
    let direction = self.direction
    return ControlPoint(
      x: min(1, max(0, from.x + direction.x * distance / aspect)),
      y: min(1, max(0, from.y + direction.y * distance)))
  }
}
