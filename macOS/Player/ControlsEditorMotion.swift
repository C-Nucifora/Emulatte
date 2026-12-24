import GameControls
import SwiftUI

extension ControlsEditorInspector {
  @ViewBuilder
  func tilt(_ control: Control, _ body: TiltControl) -> some View {
    number(control, "Maximum angle (°)", body.maxAngle, ControlLimits.tiltAngle) {
      var next = body
      next.maxAngle = $0
      return .tilt(next)
    }
    number(control, "Response (seconds)", body.responseTime, ControlLimits.tiltResponse) {
      var next = body
      next.responseTime = $0
      return .tilt(next)
    }
    Toggle(
      "Return to rest on release",
      isOn: Binding(
        get: { body.returnsToRest },
        set: {
          var next = control
          var tilt = body
          tilt.returnsToRest = $0
          next.kind = .tilt(tilt)
          model.update(next)
        }))
  }

  @ViewBuilder
  func shake(_ control: Control, _ body: ShakeControl) -> some View {
    number(control, "Strength (m/s²)", body.strength, ControlLimits.shakeStrength) {
      var next = body
      next.strength = $0
      return .shake(next)
    }
    number(control, "Duration (seconds)", body.duration, ControlLimits.shakeDuration) {
      var next = body
      next.duration = $0
      return .shake(next)
    }
  }
}
