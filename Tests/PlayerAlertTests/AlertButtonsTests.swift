import AppKit
import PlayerCore
import Testing

@testable import Emulatte

@Suite("Android alert buttons")
@MainActor
struct AlertButtonsTests {
  private func check(
    _ alert: NSAlert, titles: [String], primary: String?, destructive: String? = nil
  ) {
    #expect(alert.buttons.map { $0.title } == titles)
    let preferred = alert.window.defaultButtonCell?.title
    #expect(preferred == primary)
    for button in alert.buttons {
      #expect(button.hasDestructiveAction == (button.title == destructive))
      let key = button.title == titles.last ? "\u{1b}" : button.title == primary ? "\r" : ""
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
