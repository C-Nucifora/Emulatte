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
    // A single acknowledgement dismisses the alert with either key.
    // AppKit assigns Return when it sets the default cell, so set Escape last.
    let preferred = buttons.count == 1 ? dismiss : action
    window.defaultButtonCell = preferred?.cell as? NSButtonCell
    dismiss.keyEquivalent = "\u{1b}"
    dismiss.keyEquivalentModifierMask = []
  }

  func addUpdateActions(for question: UpdateFlow.Question, previousTooOld: Bool) -> [UpdateFlow.Choice] {
    let canRetry = question != .erase
    addActions(
      primary: canRetry ? "Try Again" : nil,
      destructive: previousTooOld ? nil : "Go Back",
      cancel: previousTooOld && !canRetry ? "OK" : "Not Now")
    var choices: [UpdateFlow.Choice] = []
    if canRetry { choices.append(.tryAgain) }
    if !previousTooOld { choices.append(.goBack) }
    choices.append(.later)
    return choices
  }
}
