import AppKit
import PlayerCore
import Testing

@testable import Emulatte

@Suite("Android alert buttons")
@MainActor
struct AlertButtonsTests {
  @Test func aQuestionThatIsOutOfDateCanBeTakenBack() async {
    let parent = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 350, height: 190), styleMask: [.titled],
      backing: .buffered, defer: false)
    parent.isReleasedWhenClosed = false
    parent.makeKeyAndOrderFront(nil)
    defer { parent.close() }
    let alert = NSAlert()
    alert.addActions(destructive: "Stop and Open")
    let news = Task {
      while alert.window.sheetParent == nil { await Task.yield() }
      alert.endSheet()
    }
    #expect(await alert.beginSheetModal(for: parent) == .abort)
    await news.value
    #expect(parent.attachedSheet == nil)
    // Without a sheet there is nothing to take back.
    alert.endSheet()
  }

  private func check(
    _ alert: NSAlert, titles: [String], primary: String?, destructive: String? = nil
  ) {
    #expect(alert.buttons.map { $0.title } == titles)
    let preferred = alert.window.defaultButtonCell?.title
    #expect(preferred == primary)
    // The builders have laid out the alert. Check the designated key view
    // even on a test Mac where Keyboard navigation is off.
    let focus = alert.window.initialFirstResponder as? NSButton
    #expect(focus?.title == (primary ?? titles.last))
    #expect(focus?.hasDestructiveAction == false)
    if NSApp.isFullKeyboardAccessEnabled {
      alert.window.makeKeyAndOrderFront(nil)
      defer { alert.window.orderOut(nil) }
      #expect(alert.window.firstResponder === focus)
    }
    for button in alert.buttons {
      #expect(button.hasDestructiveAction == (button.title == destructive))
      let key = button.title == primary ? "\r" : button.title == titles.last ? "\u{1b}" : ""
      #expect(button.keyEquivalent == key)
      if !key.isEmpty { #expect(button.keyEquivalentModifierMask.isEmpty) }
    }
  }

  @Test func diagnosticsNamesTheActionAndLeavesExtrasOff() {
    _ = NSApplication.shared
    let (sheet, apps, crashes, android) = LibraryDelegate.diagnosticsSheet()
    #expect(sheet.buttons.map { $0.title } == ["Collect", "Cancel"])
    #expect(apps.state == .off && crashes.state == .off && android.state == .off)
  }

  @Test func theSafeActionComesFirst() {
    _ = NSApplication.shared
    for title in ["Set Up Android", "Set Aside and Start Fresh"] {
      let alert = NSAlert()
      alert.addActions(primary: title)
      check(alert, titles: [title, "Cancel"], primary: title)
    }
    let trash = NSAlert()
    trash.addActions(primary: "Show in Finder", destructive: "Move to Trash")
    check(trash, titles: ["Show in Finder", "Move to Trash", "Cancel"],
          primary: "Show in Finder", destructive: "Move to Trash")
  }

  @Test func editorKeepsDiscardAfterSaveAndCancel() {
    _ = NSApplication.shared
    let alert = ControlsEditorWindow.saveChangesAlert()
    alert.layout()
    #expect(alert.buttons.map { $0.title } == ["Save", "Cancel", "Discard"])
    #expect(alert.buttons.map { $0.hasDestructiveAction } == [false, false, true])
    #expect(alert.window.defaultButtonCell?.title == "Save")
    #expect(alert.window.initialFirstResponder === alert.buttons.first)
    #expect(alert.buttons.map { $0.keyEquivalent } == ["\r", "\u{1b}", ""])
  }

  @Test func returnCannotDiscardChanges() {
    _ = NSApplication.shared
    for (action, cancel) in [
      ("Stop Android", "Keep Starting"), ("Stop Android", "Cancel"), ("Disconnect", "Cancel"),
      ("Quit Emulatte", "Cancel"), ("Force Stop", "Keep Waiting"), ("Go Back", "Cancel"),
    ] {
      let alert = NSAlert()
      alert.addActions(destructive: action, cancel: cancel)
      check(alert, titles: [action, cancel], primary: nil, destructive: action)
    }
  }

  @MainActor private final class Acknowledgement: NSObject {
    var count = 0
    @objc func accept(_ sender: NSButton) { count += 1 }
  }

  @Test func returnAndEscapeBothAcknowledgeTheOnlyChoice() throws {
    _ = NSApplication.shared
    let alert = NSAlert()
    #expect(alert.addUpdateActions(for: .erase, previousTooOld: true) == [.later])
    let ok = try #require(alert.buttons.first)
    let target = Acknowledgement()
    ok.target = target
    ok.action = #selector(Acknowledgement.accept(_:))
    for (key, code) in [("\r", UInt16(36)), ("\u{1b}", UInt16(53))] {
      let event = try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: alert.window.windowNumber, context: nil, characters: key,
        charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
      let before = target.count
      #expect(alert.acknowledgeUpdate(with: event))
      #expect(target.count == before + 1)
    }
  }

  @Test func updateChoicesFollowTheButtons() {
    _ = NSApplication.shared
    for question in [UpdateFlow.Question.verification, .failed(attempts: 2), .erase] {
      for tooOld in [true, false] {
        let alert = NSAlert()
        let choices = alert.addUpdateActions(for: question, previousTooOld: tooOld)
        let retry = question != .erase
        let titles = (retry ? ["Try Again"] : []) + (tooOld ? [] : ["Go Back"])
          + [tooOld && !retry ? "OK" : "Not Now"]
        check(alert, titles: titles, primary: retry ? "Try Again" : tooOld ? "OK" : nil,
              destructive: tooOld ? nil : "Go Back")
        let expected: [UpdateFlow.Choice] = titles.map { title in
          switch title {
          case "Try Again": .tryAgain
          case "Go Back": .goBack
          default: .later
          }
        }
        #expect(choices == expected)
      }
    }
  }
}
