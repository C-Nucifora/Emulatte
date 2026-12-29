import EngineClient
import Foundation
import Testing

@testable import PlayerInput

@Suite("Waiting to hear which editor has input")
@MainActor
struct InputDoubtTests {
  private let channel = RecordingChannel()
  private let contact = TouchContact(id: 1, x: 0.5, y: 0.5)
  private let typing = TextTyping()
  private let keys = Recorder<KeyGate.Key>()
  private let done = Recorder<String>()
  private let clock = ManualClock()

  init() {
    typing.channel = channel
    typing.delay = clock.delay
    typing.postKey = { [keys] in keys.values.append($0) }
    typing.editorChanged(notes, restarted: false)
  }

  private func press(_ name: String) -> Bool {
    typing.hold(waits: true) { [done] in done.values.append(name) }
  }
  /// Something that need not wait itself, such as a key release.
  private func follow(_ action: @escaping () -> Void) -> Bool {
    typing.hold(waits: false, action)
  }
  private func tab() { typing.post(KeyGate.Key(code: 15, isDown: true)) }
  private func guestAnswers() { typing.applied(through: channel.sequence) }

  @Test func nothingWaitsWhileTheEditorIsKnown() {
    #expect(!press("a"))
    // Backspace and modifiers do not move input. The guest keeps text behind them in order.
    for code: UInt16 in [14, 111, 42, 56] {
      typing.post(KeyGate.Key(code: code, isDown: true))
      typing.post(KeyGate.Key(code: code, isDown: false))
    }
    #expect(!press("a"))
    #expect(channel.questions.isEmpty)
  }

  @Test func aPressAfterTabWaitsForTheAnswerAndNotForTheEditor() {
    tab()
    #expect(channel.questions == [1])
    #expect(channel.keysBefore == [1: [15]])
    #expect(press("a"))
    // What follows it keeps its place, though it could go now.
    let kept = follow { [done] in done.values.append("up") }
    #expect(kept)
    typing.editorChanged(bank, restarted: false)
    #expect(done.values.isEmpty)
    guestAnswers()
    #expect(done.values == ["a", "up"])
    #expect(!press("b"))
  }

  @Test func losingFocusDropsALetterWaitingForTheNewEditor() throws {
    tab()
    let held = typing.hold(waits: true) { [typing] in typing.type("h") }
    try #require(held)
    typing.editorChanged(bank, restarted: false)
    #expect(channel.calls.isEmpty)
    typing.focusLost()
    #expect(channel.calls.isEmpty)
    clock.advance(by: TextTyping.holdPatience)
    guestAnswers()
    #expect(channel.calls.isEmpty)
    #expect(!press("b"))
  }

  @Test func keysNeverWaitForAnAnswer() {
    tab()
    typing.post(KeyGate.Key(code: 15, isDown: false))
    typing.post(KeyGate.Key(code: 105, isDown: true))
    #expect(keys.values.map(\.code) == [15, 15, 105])
    // One question at a time, until a press waits.
    #expect(channel.questions == [1])
    #expect(press("a"))
    #expect(channel.questions == [1, 2])
    typing.applied(through: 1)
    #expect(done.values.isEmpty)
    typing.applied(through: 2)
    #expect(done.values == ["a"])
  }

  @Test func aHeldTabMakesWhatFollowsWaitAgain() {
    tab()
    #expect(press("a"))
    let kept = follow { [typing] in typing.post(KeyGate.Key(code: 15, isDown: true)) }
    #expect(kept)
    #expect(press("b"))
    guestAnswers()
    #expect(done.values == ["a"])
    guestAnswers()
    #expect(done.values == ["a", "b"])
  }

  @Test(arguments: [false, true])
  func aRepeatFollowsTheRouteTakenByTheQueuedPress(typed: Bool) {
    tab()
    let original = typing.hold(waits: true) { [typing] in
      if typed { typing.textKeys.insert(36) }
      typing.post(KeyGate.Key(code: 15, isDown: true))
    }
    let repeatHeld = typing.hold(checking: { [typing] in typing.textKeys.contains(36) }) { [done] in
      done.values.append("repeat")
    }
    let release = follow { [done] in done.values.append("up") }
    #expect(original && repeatHeld && release)
    guestAnswers()
    #expect(done.values == (typed ? [] : ["repeat", "up"]))
    guestAnswers()
    #expect(done.values == ["repeat", "up"])
  }

  @Test(arguments: ["answer", "timeout", "focus lost"])
  func aReleaseDuringReplayCanMakeTheSameLetterWaitAgain(outcome: String) {
    tab()
    let original = typing.hold(waits: true) { [typing, done] in
      typing.post(KeyGate.Key(code: 28, isDown: false))
      let kept = typing.hold(waits: true) {
        done.values.append(typing.typesPassword ? "layout" : "text")
      }
      #expect(kept)
    }
    let release = follow { [done] in done.values.append("up") }
    #expect(original && release)
    guestAnswers()
    #expect(channel.questions == [1, 2])
    #expect(done.values.isEmpty)
    if outcome == "focus lost" { typing.focusLost() }
    if outcome == "answer" { guestAnswers() }
    clock.advance(by: TextTyping.holdPatience)
    guestAnswers()
    let first = outcome == "timeout" ? "layout" : "text"
    #expect(done.values == (outcome == "focus lost" ? [] : [first, "up"]))
  }

  @Test func anEditorActionCanMoveInputToo() {
    typing.editorChanged(search, restarted: false)
    typing.insert("\n", replacing: noRange)
    #expect(channel.calls == [.action(3)])
    #expect(channel.questions == [2])
    #expect(press("a"))
  }

  @Test func aClickIsAskedAboutOnceItHasReachedTheApp() {
    typing.post(.down(contact))
    #expect(press("a"))
    typing.post(.up)
    #expect(channel.questions.isEmpty)
    clock.advance(by: TextTyping.clickTravel)
    #expect(channel.questions == [1])
    guestAnswers()
    #expect(done.values == ["a"])
  }

  @Test(arguments: [false, true])
  func aLayoutChangeDropsQueuedTouchesButKeepsTyping(released: Bool) {
    let touches = Recorder<KeyGate.Touch>()
    typing.postTouch = { [touches] in touches.values.append($0) }
    typing.insert("a", replacing: noRange)
    typing.post(.down(contact))
    typing.post(.move(contact))
    if released { typing.post(.up) }
    let shift = KeyGate.Key(code: 42, isDown: true)
    typing.post(shift)
    let backspace = KeyGate.Key(code: 14, isDown: true)
    typing.post(backspace)
    #expect(press("b"))
    #expect(keys.values.isEmpty)

    // The view lost its touch coordinates. No further mouse up will arrive.
    typing.pointerLifted()
    #expect(keys.values == [shift])
    guestAnswers()
    #expect(touches.values.isEmpty)
    #expect(keys.values == [shift, backspace])
    clock.advance(by: TextTyping.clickTravel)
    #expect(channel.questions == [2])
    guestAnswers()
    #expect(done.values == ["b"])
  }

  @Test func aQueuedMouseUpCannotSettleTheNextPress() {
    let touches = Recorder<KeyGate.Touch>()
    typing.postTouch = { [touches] in touches.values.append($0) }
    typing.insert("a", replacing: noRange)
    typing.post(.down(contact))
    typing.post(.up)
    typing.post(.down(contact))
    #expect(press("b"))
    guestAnswers()
    clock.advance(by: TextTyping.clickTravel)
    #expect(channel.questions.isEmpty)
    typing.post(.up)
    #expect(touches.values == [.down(contact), .up, .down(contact), .up])
    clock.advance(by: TextTyping.clickTravel)
    #expect(channel.questions == [2])
    guestAnswers()
    #expect(done.values == ["b"])
  }

  @Test func withoutAnAnswerTheLayoutTypesUntilOneComes() {
    let changes = Recorder<Bool>()
    typing.editorPresenceChanged = { [typing] in changes.values.append(typing.usesTextSystem) }
    tab()
    #expect(press("a"))
    clock.advance(by: TextTyping.holdPatience)
    #expect(done.values == ["a"])
    #expect(typing.typesPassword && !typing.usesTextSystem)
    #expect(!press("b"))
    // An input method and dictation have no way in meanwhile.
    typing.insert("你", replacing: noRange)
    #expect(channel.calls.isEmpty)
    guestAnswers()
    #expect(!typing.typesPassword && typing.usesTextSystem)
    #expect(changes.values == [false, true])
  }

  /// The question would finish the open text in Android and not on the Mac.
  @Test func aCompositionIsNeverAskedAbout() {
    tab()
    guestAnswers()
    typing.mark("n", selection: NSRange(location: 1, length: 0), replacing: noRange)
    typing.applied(through: channel.sequence)
    typing.post(KeyGate.Key(code: 15, isDown: false))
    #expect(channel.questions == [1])
    #expect(!press("i"))
  }

  @Test func withoutAnEditorWhatWaitedIsKeys() {
    tab()
    let hadEditor = Recorder<Bool>()
    let waits = typing.hold(waits: true) { [typing] in
      hadEditor.values.append(typing.hasEditor)
    }
    #expect(waits)
    typing.editorLost()
    #expect(hadEditor.values == [false])
    typing.editorChanged(notes, restarted: false)
    #expect(!press("a"))
  }
}
