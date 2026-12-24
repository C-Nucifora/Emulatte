import GameControls
import SwiftUI

/// One list of inputs, with ways to add to it.
struct ControlsEditorBindings: View {
  let model: ControlsEditorModel
  let control: Control
  let role: BindingRole

  private var slot: ControlsEditorSlot { ControlsEditorSlot(control: control.id, role: role) }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(ControlsEditorNames.role(role, of: control.type))
        .font(.caption)
        .foregroundStyle(.secondary)
      ForEach(control.bindings(for: role), id: \.self) { binding in
        HStack {
          Text(ControlsEditorNames.binding(binding))
          Spacer()
          Button {
            model.remove(binding, from: slot)
          } label: {
            Image(systemName: "minus.circle")
          }
          .buttonStyle(.borderless)
          .help("Remove \(ControlsEditorNames.binding(binding))")
        }
      }
      HStack {
        Button(model.slot == slot ? "Press a Key…" : "Add Key") {
          if model.slot == slot { model.stopCapture() } else { model.capture(slot) }
        }
        Menu("Add Other") {
          // Esc cancels a capture, so it is offered here.
          Button("Esc key") { model.add(.key(53), to: slot) }
          Menu("Mouse") {
            ForEach(MouseButton.allCases, id: \.self) { button in
              Button(ControlsEditorNames.mouse(button)) { model.add(.mouse(button), to: slot) }
            }
          }
          // A wheel step cannot be held down.
          if !control.needsHeldBindings {
            Menu("Scroll wheel") {
              ForEach(ScrollDirection.allCases, id: \.self) { direction in
                Button(ControlsEditorNames.binding(.scroll(direction))) {
                  model.add(.scroll(direction), to: slot)
                }
              }
            }
          }
          Menu("Controller") {
            ForEach(ControllerButton.allCases, id: \.self) { button in
              Button(ControlsEditorNames.controller(button)) {
                model.add(.controller(button), to: slot)
              }
            }
            Button("Left trigger") { model.add(.trigger(.left), to: slot) }
            Button("Right trigger") { model.add(.trigger(.right), to: slot) }
          }
        }
        .fixedSize()
      }
    }
  }
}
