import GameControls
import SwiftUI

/// The timed steps of a macro.
struct ControlsEditorMacro: View {
  let model: ControlsEditorModel
  let control: Control
  let macro: MacroControl

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Repeat count")
        Spacer()
        TextField("Repeat count", value: count, format: .number)
          .labelsHidden()
          .multilineTextAlignment(.trailing)
          .frame(width: 52)
          .accessibilityIdentifier("macro-count")
        Stepper("Repeat count", value: count, in: ControlLimits.macroRuns)
          .labelsHidden()
      }
      Text("Includes the first run.")
        .font(.caption)
        .foregroundStyle(.secondary)
      Picker("Speed", selection: speed) {
        Text("0.5×").tag(MacroSpeed.half)
        Text("1×").tag(MacroSpeed.normal)
        Text("2×").tag(MacroSpeed.double)
        Text("4×").tag(MacroSpeed.quadruple)
      }
      .accessibilityIdentifier("macro-speed")
      Button("Record") { model.recordMacro(control.id) }
        .accessibilityLabel("Record macro")
      Text("Recordings store where you tap. Do not record passwords or PINs.")
        .font(.callout)
      Text(
        "Press Stop in the Android window or Escape here to finish. "
          + "The recording replaces this macro's steps. You can undo that. "
          + "Mapped keys and mouse controls are off while you record."
      )
        .font(.caption)
        .foregroundStyle(.secondary)
      ForEach(macro.steps.indices, id: \.self) { index in
        step(index)
        Divider()
      }
      Menu("Add Step") {
        let middle = ControlPoint(x: 0.5, y: 0.5)
        Button("Tap") { append(.tap(at: middle, duration: 0.05)) }
        Button("Swipe") {
          append(.swipe(from: middle, to: ControlPoint(x: 0.7, y: 0.5), duration: 0.15))
        }
        Button("Wait") { append(.wait(duration: 0.1)) }
      }
      .fixedSize()
    }
  }

  private var count: Binding<Int> {
    Binding(get: { macro.repeatCount }) { value in
      let range = ControlLimits.macroRuns
      var body = macro
      body.repeatCount = min(max(value, range.lowerBound), range.upperBound)
      update(body)
    }
  }

  private var speed: Binding<MacroSpeed> {
    Binding(get: { macro.speed }) { value in
      var body = macro
      body.speed = value
      update(body)
    }
  }

  @ViewBuilder
  private func step(_ index: Int) -> some View {
    HStack {
      Text("\(index + 1). \(name(of: macro.steps[index]))").font(.subheadline.bold())
      Spacer()
      Button {
        change { $0.swapAt(index, index - 1) }
      } label: {
        Image(systemName: "arrow.up")
      }
      .disabled(index == 0)
      .help("Move this step earlier")
      Button {
        change { $0.remove(at: index) }
      } label: {
        Image(systemName: "trash")
      }
      // A macro needs a step.
      .disabled(macro.steps.count == 1)
      .help("Delete this step")
    }
    .buttonStyle(.borderless)
    switch macro.steps[index] {
    case .tap(let at, let duration):
      point(index, "Position", at) { .tap(at: $0, duration: duration) }
      number(index, "Seconds", duration, ControlLimits.stepDuration) {
        .tap(at: at, duration: $0)
      }
    case .swipe(let from, let to, let duration):
      point(index, "Start", from) { .swipe(from: $0, to: to, duration: duration) }
      point(index, "End", to) { .swipe(from: from, to: $0, duration: duration) }
      number(index, "Seconds", duration, ControlLimits.stepDuration) {
        .swipe(from: from, to: to, duration: $0)
      }
    case .wait(let duration):
      number(index, "Seconds", duration, ControlLimits.waitDuration) { .wait(duration: $0) }
    }
  }

  private func name(of step: MacroStep) -> String {
    switch step {
    case .tap: "Tap"
    case .swipe: "Swipe"
    case .wait: "Wait"
    }
  }

  private func append(_ step: MacroStep) {
    change { $0.append(step) }
  }

  private func change(merging key: String? = nil, _ edit: (inout [MacroStep]) -> Void) {
    var body = macro
    edit(&body.steps)
    update(body, merging: key)
  }

  private func update(_ body: MacroControl, merging key: String? = nil) {
    var next = control
    next.kind = .macro(body)
    model.update(next, merging: key)
  }

  private func number(
    _ index: Int, _ title: String, _ value: Double, _ range: ClosedRange<Double>,
    step: @escaping (Double) -> MacroStep
  ) -> some View {
    ControlsEditorNumber(title: title, value: value, range: range) { new in
      change(merging: "step \(index) \(title) \(control.id)") { $0[index] = step(new) }
    } onEnd: {
      model.endMerge()
    }
  }

  @ViewBuilder
  private func point(
    _ index: Int, _ title: String, _ value: ControlPoint,
    step: @escaping (ControlPoint) -> MacroStep
  ) -> some View {
    number(index, "\(title) X", value.x, 0...1) { step(ControlPoint(x: $0, y: value.y)) }
    number(index, "\(title) Y", value.y, 0...1) { step(ControlPoint(x: value.x, y: $0)) }
  }
}
