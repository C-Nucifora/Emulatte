import GameControls
import SwiftUI

/// The settings of the selected control.
struct ControlsEditorInspector: View {
  @Bindable var model: ControlsEditorModel

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        Picker("Control", selection: $model.selection) {
          Text("None").tag(String?.none)
          ForEach(model.draft.controls) { control in
            Text(control.label.isEmpty ? control.id : control.label).tag(String?.some(control.id))
          }
        }
        if let control = model.selected {
          Text(ControlsEditorNames.type(control.type)).font(.headline)
          TextField(
            "Label",
            text: Binding(
              get: { control.label },
              set: {
                var next = control
                next.label = $0
                model.update(next, merging: "label \(control.id)")
              })
          )
          .accessibilityIdentifier("control-label")
          let fit = ControlFit(control, aspect: model.aspect)
          if fit.adjustment != nil, let position = fit.handles.first?.1 {
            LabeledContent("Position in this window", value: ControlsEditorNames.position(position))
            Text("Stored settings").font(.headline)
          }
          settings(of: control)
          ForEach(control.bindingRoles, id: \.self) { role in
            ControlsEditorBindings(model: model, control: control, role: role)
          }
        } else {
          Text("Select a control on the picture, or add one.")
            .foregroundStyle(.secondary)
        }
      }
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder
  private func settings(of control: Control) -> some View {
    switch control.kind {
    case .tap(let body), .toggle(let body), .fire(let body):
      let type = control.type
      point(control, "Position", body.at) { at in
        let next = ButtonControl(at: at, bindings: body.bindings)
        return type == .tap ? .tap(next) : type == .toggle ? .toggle(next) : .fire(next)
      }
    case .turbo(let body):
      point(control, "Position", body.at) {
        var next = body
        next.at = $0
        return .turbo(next)
      }
      number(control, "Taps per second", body.tapsPerSecond, ControlLimits.tapsPerSecond) {
        var next = body
        next.tapsPerSecond = $0
        return .turbo(next)
      }
    case .joystick(let body):
      joystick(control, body)
    case .mouseLook(let body):
      mouseLook(control, body)
    case .swipe(let body):
      swipe(control, body)
    case .pinchRotate(let body):
      pinch(control, body)
    case .tilt(let body):
      tilt(control, body)
    case .shake(let body):
      shake(control, body)
    case .macro(let body):
      ControlsEditorMacro(model: model, control: control, macro: body)
    }
  }

  @ViewBuilder
  private func joystick(_ control: Control, _ body: JoystickControl) -> some View {
    point(control, "Center", body.center) {
      var next = body
      next.center = $0
      return .joystick(next)
    }
    number(control, "Radius", body.radius, ControlLimits.joystickRadius) {
      var next = body
      next.radius = $0
      return .joystick(next)
    }
    number(control, "Dead zone", body.deadZone, ControlLimits.deadZone) {
      var next = body
      next.deadZone = $0
      return .joystick(next)
    }
    number(control, "Travel seconds", body.travelTime, ControlLimits.travelTime) {
      var next = body
      next.travelTime = $0
      return .joystick(next)
    }
    stickPicker(control, body.stick) {
      var next = body
      next.stick = $0
      return .joystick(next)
    }
  }

  @ViewBuilder
  private func mouseLook(_ control: Control, _ body: MouseLookControl) -> some View {
    let region = body.region
    let side = ControlLimits.regionSide.lowerBound
    let changed = { (change: (inout MouseLookControl) -> Void) -> ControlKind in
      var next = body
      change(&next)
      return .mouseLook(next)
    }
    // The rectangle stays on the display.
    number(control, "Left", region.x, 0...max(0, 1 - region.width)) { value in
      changed { $0.region.x = value }
    }
    number(control, "Top", region.y, 0...max(0, 1 - region.height)) { value in
      changed { $0.region.y = value }
    }
    number(control, "Width", region.width, side...max(side, 1 - region.x)) { value in
      changed { $0.region.width = value }
    }
    number(control, "Height", region.height, side...max(side, 1 - region.y)) { value in
      changed { $0.region.height = value }
    }
    number(control, "Sensitivity", body.sensitivity, ControlLimits.sensitivity) { value in
      changed { $0.sensitivity = value }
    }
    Toggle(
      "Invert vertical",
      isOn: Binding(
        get: { body.invertY },
        set: { value in
          var next = control
          next.kind = changed { $0.invertY = value }
          model.update(next)
        }))
    stickPicker(control, body.stick) { value in changed { $0.stick = value } }
    number(control, "Stick speed", body.stickSpeed, ControlLimits.stickSpeed) { value in
      changed { $0.stickSpeed = value }
    }
    number(control, "Dead zone", body.deadZone, ControlLimits.deadZone) { value in
      changed { $0.deadZone = value }
    }
  }

  @ViewBuilder
  private func swipe(_ control: Control, _ body: SwipeControl) -> some View {
    let changed = { (change: (inout SwipeControl) -> Void) -> ControlKind in
      var next = body
      change(&next)
      return .swipe(next)
    }
    point(control, "Start", body.from) { value in changed { $0.from = value } }
    number(control, "Angle", body.angle, ControlLimits.swipeAngle) { value in
      changed { $0.angle = value }
    }
    number(control, "Distance", body.distance, ControlLimits.swipeDistance) { value in
      changed { $0.distance = value }
    }
    number(control, "Seconds", body.duration, ControlLimits.swipeDuration) { value in
      changed { $0.duration = value }
    }
  }

  @ViewBuilder
  private func pinch(_ control: Control, _ body: PinchRotateControl) -> some View {
    let changed = { (change: (inout PinchRotateControl) -> Void) -> ControlKind in
      var next = body
      change(&next)
      return .pinchRotate(next)
    }
    point(control, "Center", body.center) { value in changed { $0.center = value } }
    number(control, "Radius", body.radius, ControlLimits.pinchRadius) { value in
      changed { $0.radius = value }
    }
    Toggle(
      "Follow trackpad gestures",
      isOn: Binding(
        get: { body.trackpad },
        set: { value in
          var next = control
          next.kind = changed { $0.trackpad = value }
          model.update(next)
        }))
    number(control, "Zoom speed", body.zoomSpeed, ControlLimits.zoomSpeed) { value in
      changed { $0.zoomSpeed = value }
    }
    number(control, "Degrees per second", body.rotationSpeed, ControlLimits.rotationSpeed) {
      value in
      changed { $0.rotationSpeed = value }
    }
  }

  func number(
    _ control: Control, _ title: String, _ value: Double, _ range: ClosedRange<Double>,
    kind: @escaping (Double) -> ControlKind
  ) -> some View {
    ControlsEditorNumber(title: title, value: value, range: range) {
      var next = control
      next.kind = kind($0)
      model.update(next, merging: "\(title) \(control.id)")
    } onEnd: {
      model.endMerge()
    }
  }

  @ViewBuilder
  private func point(
    _ control: Control, _ title: String, _ value: ControlPoint,
    kind: @escaping (ControlPoint) -> ControlKind
  ) -> some View {
    number(control, "\(title) X", value.x, 0...1) { kind(ControlPoint(x: $0, y: value.y)) }
    number(control, "\(title) Y", value.y, 0...1) { kind(ControlPoint(x: value.x, y: $0)) }
  }

  private func stickPicker(
    _ control: Control, _ stick: ControllerSide?,
    kind: @escaping (ControllerSide?) -> ControlKind
  ) -> some View {
    Picker(
      "Controller stick",
      selection: Binding(
        get: { stick },
        set: {
          var next = control
          next.kind = kind($0)
          model.update(next)
        })
    ) {
      Text("None").tag(ControllerSide?.none)
      Text("Left").tag(ControllerSide?.some(.left))
      Text("Right").tag(ControllerSide?.some(.right))
    }
  }
}

/// A slider and a field for one value. Both keep it inside `range`.
struct ControlsEditorNumber: View {
  let title: String
  let value: Double
  let range: ClosedRange<Double>
  let onChange: (Double) -> Void
  let onEnd: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        Text(title).font(.caption).foregroundStyle(.secondary)
        Spacer()
        TextField(
          title,
          value: Binding(get: { value }, set: { set($0) }),
          format: .number.precision(.fractionLength(0...3))
        )
        .labelsHidden()
        .multilineTextAlignment(.trailing)
        .frame(width: 70)
      }
      // A slider needs room between its ends.
      if range.lowerBound < range.upperBound {
        Slider(value: Binding(get: { value }, set: { set($0) }), in: range) {
          Text(title)
        } onEditingChanged: { editing in
          if !editing { onEnd() }
        }
        .labelsHidden()
      }
    }
  }

  private func set(_ new: Double) {
    onChange(min(max(new, range.lowerBound), range.upperBound))
  }
}
