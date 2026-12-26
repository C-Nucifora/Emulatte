import AppKit
import Carbon.HIToolbox
import CoreGraphics
import GameControls
import PlayerInput
import SwiftUI

/// The window gets undo: and redo: before its delegate. A text editor can
/// handle either action first or use its own undo manager through the window.
@MainActor
final class ControlsProfileWindow: NSWindow {
  weak var editor: ControlsEditorModel?

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, Int(event.keyCode) == kVK_Escape, let recording = editor?.recording {
      recording.finish()
      return
    }
    super.sendEvent(event)
  }

  // Edit > Delete uses delete:, which needs a selection in a text view.
  // Give the field its line-editing command before the menu sees the key.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.type == .keyDown, Int(event.keyCode) == kVK_Delete,
      event.modifierFlags.intersection([.command, .shift, .control, .option, .function]) == .command,
      let text = firstResponder as? NSTextView, text.isEditable, text.selectedRange().length == 0
    {
      text.doCommand(by: #selector(NSStandardKeyBindingResponding.deleteToBeginningOfLine(_:)))
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  override func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(undoProfile(_:)):
      guard editor?.recording == nil else { return false }
      if let text = firstResponder as? NSTextView { return text.undoManager?.canUndo == true }
      return isKeyWindow && editor?.document.pending == nil && editor?.document.history.canUndo == true
    case #selector(redoProfile(_:)):
      guard editor?.recording == nil else { return false }
      if let text = firstResponder as? NSTextView { return text.undoManager?.canRedo == true }
      return isKeyWindow && editor?.document.pending == nil && editor?.document.history.canRedo == true
    default: return super.validateMenuItem(item)
    }
  }

  @objc(undo:) func undoProfile(_ sender: Any?) {
    guard isKeyWindow, editor?.recording == nil else { return }
    if let text = firstResponder as? NSTextView {
      text.undoManager?.undo()
    } else if editor?.document.pending == nil {
      editor?.undo()
    }
  }

  @objc(redo:) func redoProfile(_ sender: Any?) {
    guard isKeyWindow, editor?.recording == nil else { return }
    if let text = firstResponder as? NSTextView {
      text.undoManager?.redo()
    } else if editor?.document.pending == nil {
      editor?.redo()
    }
  }
}

/// The editor in its own window. Keep it until `onClose` runs.
@MainActor
final class ControlsEditorWindow: NSObject, NSWindowDelegate, NSMenuItemValidation {
  private let model: ControlsEditorModel
  private let window: ControlsProfileWindow
  private var awaitingClose = false
  var onClose: (() -> Void)?
  var placementChanged: (() -> Void)?
  private(set) var placement: ControlsPlacementView?

  /// - Parameters:
  ///   - document: the saved controls and any changes a forced close left unsaved.
  ///   - input: the Android window that supplies pointer gestures.
  ///   - displaySize: the display's size in pixels.
  ///   - availability: follows the game window while this editor is open.
  ///   - onSaved: gets each saved profile and whether it was saved during placement.
  init(
    document: ProfileDocument, input: InputView, displaySize: CGSize,
    availability: PlacementAvailability, toggleKey: UInt16 = ControlsEvents.toggleKey,
    onSaved: @escaping @MainActor (ControlProfile, Bool) -> Void
  ) {
    model = ControlsEditorModel(
      document: document, displaySize: displaySize, toggleKey: toggleKey,
      availability: availability, onSaved: onSaved)
    window = ControlsProfileWindow(
      contentViewController: NSHostingController(rootView: ControlsEditorView(model: model)))
    super.init()
    window.title = "Game Controls for \(document.files.title)"
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    window.collectionBehavior = [.fullScreenPrimary]
    window.tabbingMode = .disallowed
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: 1040, height: 700))
    window.editor = model
    window.delegate = self
    model.input = input
    model.followPicture(input.pictureSize, displayed: input.pictureRect.size)
    model.window = window
    model.placeInGame = { [weak self] in self?.place() }
    window.center()
    window.setFrameAutosaveName("Emulatte.ControlsEditor")
  }

  func show() {
    if placement != nil {
      finishPlacement(returnToEditor: true)
    } else {
      window.makeKeyAndOrderFront(nil)
    }
  }

  var canPlace: Bool { model.canPlace }

  func setMotionSupport(_ supported: Bool) { model.engineHasMotion = supported }

  func place() {
    guard canPlace, let input = model.input, let display = input.window,
      let content = display.contentView
    else { return }
    window.makeFirstResponder(nil)
    model.stopCapture()
    model.endDrag()
    let wasVisible = window.isVisible
    let layer = ControlsPlacementView(model: model) { [weak self] in
      guard let self else { return }
      let needsEditor = wasVisible || document.hasUnsavedChanges
        || document.pending != nil || document.message != nil
      finishPlacement(returnToEditor: needsEditor)
    }
    placement = layer
    layer.frame = content.bounds
    content.addSubview(layer)
    alignPlacement()
    if let selected = model.selected, let handle = selected.handles(aspect: model.aspect).first?.0 {
      model.select(PlacementTarget(selected.id, handle))
    }
    placementChanged?()
    window.orderOut(nil)
    display.makeKeyAndOrderFront(nil)
    display.makeFirstResponder(layer)
    layer.announce(
      layer,
      "Editing game controls. Press Tab to select a handle and use the arrow keys to move it. Press Escape to finish.")
  }

  func alignPlacement() {
    guard let input = model.input else { return }
    if let placement {
      placement.align(to: input.convert(input.pictureRect, to: placement), displaySize: input.pictureSize)
    } else {
      model.followPicture(input.pictureSize, displayed: input.pictureRect.size)
    }
  }

  private func finishPlacement(returnToEditor: Bool) {
    guard let placement else { return }
    placement.endDrag()
    placement.removeFromSuperview()
    self.placement = nil
    model.placementTarget = nil
    model.markerSizes.removeAll()
    placementChanged?()
    if returnToEditor { window.makeKeyAndOrderFront(nil) }
  }

  var document: ProfileDocument { model.document }
  var recording: MacroRecording? { model.recording }

  private var canEdit: Bool {
    window.isKeyWindow && model.recording == nil && document.pending == nil
  }

  private var editingControls: Bool {
    canEdit && !(window.firstResponder is NSText)
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(saveDocument(_:)):
      return canEdit && document.canSave
    case #selector(delete(_:)): return editingControls && model.selected != nil
    default: return true
    }
  }

  @objc func saveDocument(_ sender: Any?) {
    guard canEdit, document.canSave else { return }
    model.save()
  }

  @objc func delete(_ sender: Any?) {
    if editingControls { model.deleteSelected() }
  }

  static func saveChangesAlert() -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "Save changes to the game controls?"
    alert.informativeText = "Discard removes the unsaved changes."
    alert.addActions(primary: "Save")
    // Keep Discard third, separate from Save and Cancel.
    alert.addButton(withTitle: "Discard").hasDestructiveAction = true
    return alert
  }

  /// AppKit needs an immediate answer. Cancel the close while a write is
  /// pending and retry it from the run loop once the write succeeds.
  func confirmClose(retry: @escaping @MainActor @Sendable () -> Void) -> Bool {
    model.recording?.finish(showEditor: false)
    guard !awaitingClose else { return false }
    if document.pending == nil {
      guard document.hasUnsavedChanges else { return true }
      let alert = Self.saveChangesAlert()
      switch alert.runModal() {
      case .alertFirstButtonReturn: model.save(placing: placement != nil)
      case .alertThirdButtonReturn: model.revert()
      default: return false
      }
    }
    guard let operation = document.pending else { return false }
    awaitingClose = true
    Task { [weak self] in
      let success = await operation.value
      // Calling terminate from the main queue would hold up the same queue
      // that finishes closing the display.
      RunLoop.main.perform(inModes: [.default]) { [weak self] in
        MainActor.assumeIsolated {
          guard let self, self.awaitingClose else { return }
          self.awaitingClose = false
          if success { retry() } else { self.show() }
        }
      }
    }
    return false
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    confirmClose { [weak self] in self?.window.performClose(nil) }
  }

  func windowWillBeginSheet(_ notification: Notification) { model.hasEditorSheet = true }
  func windowDidEndSheet(_ notification: Notification) { model.hasEditorSheet = false }

  func windowDidResignKey(_ notification: Notification) {
    model.stopCapture()
  }

  /// Closes without asking, for when the display window goes away.
  func close() { window.close() }

  func windowWillClose(_ notification: Notification) {
    awaitingClose = false
    finishPlacement(returnToEditor: false)
    model.recording?.finish(showEditor: false)
    model.stopCapture()
    onClose?()
  }
}
