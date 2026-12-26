import GameControls
import SwiftUI

struct StartingLayoutSheet: View {
  let model: ControlsEditorModel
  @Environment(\.dismiss) private var dismiss
  @State private var selection: String? = ControlPresets.movementAndLook.id
  @FocusState private var listFocused: Bool

  private var selected: ControlPresets.Preset? {
    model.startingLayouts.first { $0.id == selection }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Choose a Starting Layout")
        .font(.title2.bold())
        .accessibilityAddTraits(.isHeader)
      Text("Choose a layout, then move the controls to match your game.")
      List(model.startingLayouts, selection: $selection) { layout in
        let summary = layout.summary { ControlsEditorNames.key($0) }
        VStack(alignment: .leading, spacing: 3) {
          Text(layout.title).fontWeight(.medium)
          Text(summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(layout.title)
        .accessibilityValue(summary)
      }
      .accessibilityLabel("Starting layouts")
      .focused($listFocused)
      .frame(height: 300)
      if !model.draft.controls.isEmpty {
        Text(
          "Replace your current controls? You can undo this change. Your saved layout won’t change until you save."
        )
        .fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        if model.draft.controls.isEmpty {
          Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
          Button("Use Layout", action: apply)
            .keyboardShortcut(.defaultAction)
            .disabled(selected == nil)
        } else {
          Button("Cancel") { dismiss() }.keyboardShortcut(.defaultAction)
          Button("Replace Controls", role: .destructive, action: apply)
            .focusable(true, interactions: .edit)
            .onKeyPress(.space) {
              apply()
              return .handled
            }
            .disabled(selected == nil)
        }
      }
    }
    .padding(20)
    .frame(width: 560)
    .onAppear { listFocused = true }
    .onExitCommand { dismiss() }
  }

  private func apply() {
    guard let selected else { return }
    model.applyStartingLayout(selected)
    dismiss()
  }
}
