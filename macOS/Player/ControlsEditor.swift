import AppKit
import GameControls
import SwiftUI

struct ControlsEditorView: View {
  let model: ControlsEditorModel
  @State private var choosingLayout = false
  @FocusState private var layoutFocused: Bool
  @AccessibilityFocusState private var layoutAccessibilityFocused: Bool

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
              .disabled(!model.canPlace)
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
    .sheet(isPresented: $choosingLayout, onDismiss: restoreLayoutFocus) {
      StartingLayoutSheet(model: model)
    }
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
      Button("Starting Layout…", action: chooseLayout)
        .focusable(true, interactions: .edit)
        .focused($layoutFocused)
        .onKeyPress(.space) {
          chooseLayout()
          return .handled
        }
        .accessibilityLabel("Starting Layout…")
        .accessibilityFocused($layoutAccessibilityFocused)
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

  private func chooseLayout() {
    model.stopCapture()
    model.window?.makeFirstResponder(nil)
    layoutFocused = false
    layoutAccessibilityFocused = false
    choosingLayout = true
  }

  private func restoreLayoutFocus() {
    guard model.window?.isVisible == true else { return }
    layoutFocused = true
    layoutAccessibilityFocused = true
  }

  @ViewBuilder
  private var notices: some View {
    let warnings = model.warnings
    let recovered = model.document.recoveredDrafts
    let adjusted = model.draft.controls.map { model.fit($0) }
      .filter { $0.adjustment != nil }
    if model.document.message != nil || !recovered.isEmpty || !warnings.isEmpty || !adjusted.isEmpty {
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 4) {
          if let message = model.document.message { Text(message) }
          if !recovered.isEmpty {
            HStack {
              Menu("Recovered Drafts") {
                ForEach(recovered.indices, id: \.self) { index in
                  let copy = recovered[index]
                  let date = copy.date.formatted(date: .abbreviated, time: .standard)
                  Button("Draft \(index + 1) · \(date)") { model.recover(copy) }
                }
              }
              .fixedSize()
              Text("Review a draft before saving. Undo returns to your previous layout.")
            }
          }
          ForEach(adjusted, id: \.control.id) { fit in
            if let note = ControlsEditorNames.adjustment(fit) {
              Button {
                model.selection = fit.control.id
              } label: {
                Label(note, systemImage: "info.circle")
              }
              .buttonStyle(.plain)
            }
          }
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
