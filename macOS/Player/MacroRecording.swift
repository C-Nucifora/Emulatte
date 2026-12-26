import AppKit
import GameControls
import PlayerInput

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

final class RecordingIndicator: NSVisualEffectView {
  private let label = NSTextField(labelWithString: "Waiting for Android…")
  private let button = NSButton(title: "Stop", target: nil, action: nil)
  private var stop: (() -> Void)?

  convenience init(stop: @escaping () -> Void) {
    self.init(frame: .zero)
    self.stop = stop
    material = .hudWindow
    blendingMode = .withinWindow
    wantsLayer = true
    layer?.cornerRadius = 10
    layer?.masksToBounds = true

    let dot = NSTextField(labelWithString: "●")
    dot.textColor = .systemRed
    dot.setAccessibilityElement(false)
    label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
    button.target = self
    button.action = #selector(finish)
    button.setAccessibilityLabel("Stop recording")
    let row = NSStackView(views: [dot, label, button])
    row.orientation = .horizontal
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 8),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
    ])
  }

  func install(in content: NSView) {
    self.translatesAutoresizingMaskIntoConstraints = false
    // Keep Stop outside the guest view so Android cannot claim its VoiceOver hit test.
    content.addSubview(self)
    NSLayoutConstraint.activate([
      self.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
      self.centerXAnchor.constraint(equalTo: content.centerXAnchor),
    ])
  }

  func setReady(_ ready: Bool) {
    label.stringValue = ready ? "Recording" : "Waiting for Android…"
  }

  @objc private func finish() { stop?() }

  // The picture under the label, dot and padding still accepts gestures.
  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let hit = super.hitTest(point), hit === button || hit.isDescendant(of: button) else {
      return nil
    }
    return hit
  }
}

/// Owned by the editor only while its Android window is recording.
@MainActor
final class MacroRecording {
  private weak var editor: ControlsEditorModel?
  private let input: InputView
  private let id: String
  private var indicator: RecordingIndicator?
  private var announcedStart = false
  private var recorder = MacroRecorder(tapThreshold: 4)

  init(editor: ControlsEditorModel, input: InputView, id: String) {
    self.editor = editor
    self.input = input
    self.id = id
  }

  func start(in display: NSWindow, content: NSView) {
    let badge = RecordingIndicator { [weak self] in self?.finish() }
    badge.install(in: content)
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
    displaySizeChanged()
  }

  /// The editor can cover the whole window. Until the new frame appears,
  /// InputView rejects touches on the old picture.
  func displaySizeChanged() {
    let ready = input.sourceSize.width > 0 && input.sourceSize.height > 0
    indicator?.setReady(ready)
    if ready && !announcedStart {
      announcedStart = true
      announce("Macro recording started.", in: input.window)
    }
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
