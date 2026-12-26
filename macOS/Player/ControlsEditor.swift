import GameControls
import SwiftUI

struct ControlsEditorView: View {
  let model: ControlsEditorModel

  var body: some View {
    VStack(spacing: 0) {
      bar
      Divider()
      HStack(spacing: 0) {
        VStack(spacing: 0) {
          HStack {
            Text("Line up the controls with the game in its window.")
              .font(.callout)
            Button("Place in Game…") { model.placeInGame?() }
              .disabled(!model.draft.hasPositions)
          }
          .padding(8)
          ControlsEditorCanvas(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        Divider()
        ControlsEditorInspector(model: model)
          .frame(width: 300)
      }
      notices
    }
    .frame(minWidth: 760, minHeight: 480)
    .disabled(model.document.pending != nil || model.recording != nil)
    .onChange(of: model.document.hasUnsavedChanges, initial: true) {
      model.window?.isDocumentEdited = model.document.hasUnsavedChanges
    }
    .onDisappear { model.stopCapture() }
  }

  private var bar: some View {
    HStack(spacing: 8) {
      Menu("Add") {
        ForEach(ControlType.allCases, id: \.self) { type in
          Button(ControlsEditorNames.type(type)) { model.add(type) }
            .disabled(!model.canAdd(type))
        }
      }
      .fixedSize()
      Button(action: model.deleteSelected) { Label("Delete", systemImage: "trash") }
        .disabled(model.selection == nil)
        .help("Delete the selected control (⌘⌫)")
      Button(action: model.undo) { Label("Undo", systemImage: "arrow.uturn.backward") }
        .disabled(!model.document.history.canUndo)
        .help("Undo (⌘Z)")
      Button(action: model.redo) { Label("Redo", systemImage: "arrow.uturn.forward") }
        .disabled(!model.document.history.canRedo)
        .help("Redo (⇧⌘Z)")
      Spacer()
      Menu("Presets") {
        ForEach(ControlPresets.all) { preset in
          Button(preset.title) { model.apply(preset) }
        }
      }
      .fixedSize()
      .help("Replace the controls with a starting layout")
      Button("Import…", action: model.importFile)
      Button("Export…", action: model.exportFile)
      Button("Revert", action: model.revert)
        .disabled(!model.document.hasUnsavedChanges)
      Button("Save") { model.save() }
        .buttonStyle(.borderedProminent)
        .disabled(!model.document.canSave)
    }
    .labelStyle(.iconOnly)
    .padding(10)
  }

  @ViewBuilder
  private var notices: some View {
    let warnings = model.warnings
    if model.document.message != nil || !warnings.isEmpty {
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          if let message = model.document.message { Text(message) }
          ForEach(warnings, id: \.self) { warning in
            Button {
              model.selection = warning.controls.first
            } label: {
              Label(
                ControlsEditorNames.warning(warning, in: model.draft),
                systemImage: "exclamationmark.triangle")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
      }
      .frame(height: 76)
    }
  }
}
