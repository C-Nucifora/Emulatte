import AppKit
import PlayerCore

extension NSAlert {
  /// AppKit puts the first button on the trailing side and gives it Return.
  /// When the only action is destructive, leave Return unassigned.
  func addActions(primary: String? = nil, destructive: String? = nil, cancel: String = "Cancel") {
    let action = primary.map { addButton(withTitle: $0) }
    let danger = destructive.map { addButton(withTitle: $0) }
    danger?.hasDestructiveAction = true
    let dismiss = addButton(withTitle: cancel)
    layout()
    danger?.keyEquivalent = ""
    action?.keyEquivalent = "\r"
    action?.keyEquivalentModifierMask = []
    setDefaultAndFocus(primary: action, dismiss: dismiss)
    dismiss.keyEquivalent = "\u{1b}"
    dismiss.keyEquivalentModifierMask = []
  }

  private func setDefaultAndFocus(primary: NSButton?, dismiss: NSButton) {
    window.defaultButtonCell = primary?.cell as? NSButtonCell
    // Space presses the focused button even when Return has no default.
    window.initialFirstResponder = primary ?? dismiss
  }

  /// Takes back a question that is a sheet. Its caller gets `.abort`.
  func endSheet() {
    window.sheetParent?.endSheet(window, returnCode: .abort)
  }

  /// A button can have only one key equivalent. Leave Return on OK and
  /// accept Escape only while this window is asking for acknowledgement.
  func runUpdateModal() -> NSApplication.ModalResponse {
    guard buttons.count == 1 else { return runModal() }
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      self.acknowledgeUpdate(with: event) ? nil : event
    }
    defer { if let monitor { NSEvent.removeMonitor(monitor) } }
    return runModal()
  }

  func acknowledgeUpdate(with event: NSEvent) -> Bool {
    guard buttons.count == 1, let ok = buttons.first, !ok.hasDestructiveAction,
      event.windowNumber == window.windowNumber, event.type == .keyDown,
      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
      let key = event.charactersIgnoringModifiers, key == "\u{1b}" || key == ok.keyEquivalent
    else { return false }
    ok.performClick(nil)
    return true
  }

  func addUpdateActions(for question: UpdateFlow.Question, previousTooOld: Bool) -> [UpdateFlow.Choice] {
    let canRetry = question != .erase
    if previousTooOld && !canRetry {
      let ok = addButton(withTitle: "OK")
      ok.keyEquivalent = "\r"
      ok.keyEquivalentModifierMask = []
      layout()
      setDefaultAndFocus(primary: ok, dismiss: ok)
      return [.later]
    }
    addActions(
      primary: canRetry ? "Try Again" : nil,
      destructive: previousTooOld ? nil : "Go Back",
      cancel: "Not Now")
    var choices: [UpdateFlow.Choice] = []
    if canRetry { choices.append(.tryAgain) }
    if !previousTooOld { choices.append(.goBack) }
    choices.append(.later)
    return choices
  }
}
