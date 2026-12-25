import AppKit
import GameControls
import SwiftUI

/// The editor in its own window. Keep it until `onClose` runs.
@MainActor
final class ControlsEditorWindow: NSObject, NSWindowDelegate {
  private let model: ControlsEditorModel
  private let window: NSWindow
  var onClose: (() -> Void)?

  /// - Parameters:
  ///   - draft: changes a forced close left unsaved, to open with.
  ///   - preview: the app's last frame, or nil to edit over a plain background.
  ///   - displaySize: the display's size in pixels.
  ///   - onSaved: gets each saved profile.
  init(
    package: String, title: String, store: ProfileStore, draft: ControlProfile? = nil,
    preview: NSImage?, displaySize: CGSize, toggleKey: UInt16 = ControlsEvents.toggleKey,
    onSaved: @escaping (ControlProfile) -> Void
  ) {
    model = ControlsEditorModel(
      package: package, title: title, store: store, draft: draft, preview: preview,
      displaySize: displaySize, toggleKey: toggleKey, onSaved: onSaved)
    window = NSWindow(
      contentViewController: NSHostingController(rootView: ControlsEditorView(model: model)))
    super.init()
    window.title = "Game Controls for \(title)"
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    window.collectionBehavior = [.fullScreenPrimary]
    window.tabbingMode = .disallowed
    window.isReleasedWhenClosed = false
    window.setContentSize(NSSize(width: 1040, height: 700))
    window.delegate = self
    model.window = window
    window.center()
  }

  func show() {
    window.makeKeyAndOrderFront(nil)
  }

  /// The profile as edited, if it differs from the saved one.
  var unsavedDraft: ControlProfile? { model.hasUnsavedChanges ? model.draft : nil }

  /// Offers to keep unsaved changes. False when the user cancels. Ask this
  /// before quitting.
  func confirmClose() -> Bool {
    guard model.hasUnsavedChanges else { return true }
    let alert = NSAlert()
    alert.messageText = "Save changes to the game controls?"
    alert.informativeText = "Changes you do not save are lost."
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Discard")
    switch alert.runModal() {
    case .alertFirstButtonReturn: return model.save()
    case .alertThirdButtonReturn: return true
    default: return false
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool { confirmClose() }

  func windowDidResignKey(_ notification: Notification) {
    model.stopCapture()
  }

  /// Closes without asking, for when the display window goes away.
  func close() { window.close() }

  func windowWillClose(_ notification: Notification) {
    model.stopCapture()
    onClose?()
  }
}
