extension ControlEngine {
  /// While held, the mouse steers instead of moving the mouse-look finger.
  mutating func beginMouseTilt(_ index: Int) {
    mouseTiltIndex = index
    mouseTilt = .zero
  }

  mutating func endMouseTilt() {
    guard let index = mouseTiltIndex, case .tilt(let body) = profile.controls[index].kind
    else { return }
    mouseTiltIndex = nil
    updateTilt(index, body)
  }

  mutating func steer(dx: Double, dy: Double) -> Bool {
    guard let index = mouseTiltIndex, case .tilt(let body) = profile.controls[index].kind
    else { return false }
    // Right and down are positive in the window. Full travel is 200 points.
    let next = mouseTilt + Vector(x: -dx, y: dy) * (1.0 / 200)
    let length = next.length
    guard length.isFinite else { return true }
    mouseTilt = next * (1 / max(1, length))
    motion.tilt(mouseTilt, control: body, at: now)
    return true
  }

  mutating func updateTilt(_ index: Int, _ body: TiltControl) {
    guard mouseTiltIndex == nil else { return }
    let left = isHeld(.left, of: index), right = isHeld(.right, of: index)
    let forward = isHeld(.up, of: index), back = isHeld(.down, of: index)
    guard body.returnsToRest || left || right || forward || back else { return }
    let direction = Vector(
      x: (left ? 1 : 0) - (right ? 1 : 0),
      y: (back ? 1 : 0) - (forward ? 1 : 0))
    motion.tilt(direction, control: body, at: now)
  }
}
