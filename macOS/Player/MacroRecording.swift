import AppKit
import GameControls
import PlayerInput
import SwiftUI

extension ControlsEditorModel {
  func recordMacro(_ id: String) {
    guard recording == nil, document.pending == nil, let input, let display = input.window,
      let content = display.contentView
    else {
      return
    }
    stopCapture()
    window?.makeFirstResponder(nil)
    endMerge()
    let session = MacroRecording(editor: self, input: input, id: id)
    recording = session
    session.start(in: display, content: content)
  }
}

private struct RecordingIndicator: View {
  let stop: () -> Void

  var body: some View {
    HStack {
      Circle().fill(.red).frame(width: 10, height: 10)
      Text("Recording").bold()
      Button("Stop", action: stop).accessibilityLabel("Stop recording")
    }
    .padding(8)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    .fixedSize()
  }
}

/// Owned by the editor only while its Android window is recording.
@MainActor
final class MacroRecording {
  private weak var editor: ControlsEditorModel?
  private let input: InputView
  private let id: String
  private var indicator: NSView?
  private var recorder = MacroRecorder(tapThreshold: 4)

  init(editor: ControlsEditorModel, input: InputView, id: String) {
    self.editor = editor
    self.input = input
    self.id = id
  }

  func start(in display: NSWindow, content: NSView) {
    let badge = NSHostingView(rootView: RecordingIndicator { [weak self] in self?.finish() })
    badge.translatesAutoresizingMaskIntoConstraints = false
    // Keep Stop outside the guest view so Android cannot claim its VoiceOver hit test.
    content.addSubview(badge)
    NSLayoutConstraint.activate([
      badge.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
      badge.centerXAnchor.constraint(equalTo: content.centerXAnchor),
    ])
    indicator = badge
    input.onPointerDown = { [weak self] contact, time in
      self?.recorder.begin(at: ControlPoint(x: contact.x, y: contact.y), time: time)
    }
    input.onPointerUp = { [weak self] contact, time in
      guard let self else { return }
      recorder.end(
        at: ControlPoint(x: contact.x, y: contact.y), time: time, displaySize: input.sourceSize)
      if recorder.isFull { finish() }
    }
    display.makeKeyAndOrderFront(nil)
    display.makeFirstResponder(input)
    announce("Macro recording started.", in: display)
  }

  func finish(showEditor: Bool = true) {
    input.onPointerDown = nil
    input.onPointerUp = nil
    indicator?.removeFromSuperview()
    indicator = nil
    guard let editor else { return }
    editor.recording = nil
    if showEditor { editor.window?.makeKeyAndOrderFront(nil) }
    announce("Macro recording stopped.", in: editor.window)
    var notices: [String] = []
    if recorder.isFull {
      notices.append("Recording stopped. A macro can hold up to \(ControlLimits.macroSteps) steps.")
    }
    if recorder.shortenedHold {
      notices.append("Touches longer than 60 seconds were shortened to 60 seconds.")
    }
    let steps = recorder.stop()
    guard !steps.isEmpty, var control = editor.draft.controls.first(where: { $0.id == id }),
      case .macro(var body) = control.kind
    else { return }
    body.steps = steps
    control.kind = .macro(body)
    editor.update(control)
    if !notices.isEmpty { editor.document.message = notices.joined(separator: " ") }
  }

  private func announce(_ message: String, in window: NSWindow?) {
    guard let window else { return }
    NSAccessibility.post(
      element: window, notification: .announcementRequested,
      userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }
}
