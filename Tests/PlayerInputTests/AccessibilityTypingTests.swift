import EngineClient
import Foundation
import Testing

@testable import PlayerInput

@MainActor
@Suite("Typing after an accessibility press")
struct AccessibilityTypingTests {
  private let typing = TextTyping()
  private let channel = RecordingChannel()
  private let clock = ManualClock()

  init() {
    typing.channel = channel
    typing.delay = clock.delay
  }

  @Test(arguments: [false, true])
  func waitsForTheEditorAndItsAnswer(editorFirst: Bool) throws {
    if editorFirst { typing.editorChanged(notes, restarted: false) }
    typing.activateAccessibilityField(display: 9, password: false)
    #expect(!typing.hasAccessibilityTyping)
    if !editorFirst {
      #expect(channel.questions.isEmpty)
      typing.editorChanged(notes, restarted: false)
    }
    let question = try #require(channel.questions.last)
    typing.applied(through: question - 1)
    #expect(!typing.hasAccessibilityTyping)
    typing.applied(through: question)
    #expect(typing.hasAccessibilityTyping)
    typing.editorChanged(notes, restarted: true)
    #expect(typing.hasAccessibilityTyping)
    // The same editor metadata can describe another field.
    typing.editorChanged(notes, restarted: false)
    #expect(!typing.hasAccessibilityTyping)
  }

  @Test func requiresTheSameDisplayAndPasswordState() {
    var raw = notes
    raw.inputType = 0
    for (editor, display, password) in [
      (notes, 3, false), (notes, 9, true), (bank, 9, false), (raw, 9, false),
    ] {
      typing.editorChanged(editor, restarted: false)
      typing.activateAccessibilityField(display: display, password: password)
      typing.applied(through: channel.sequence)
      #expect(!typing.hasAccessibilityTyping)
    }
    typing.editorChanged(notes, restarted: false)
    typing.activateAccessibilityField(display: 9, password: true)
    typing.editorChanged(bank, restarted: false)
    typing.applied(through: channel.sequence)
    #expect(typing.hasAccessibilityTyping)
    #expect(typing.typesPassword && !typing.usesTextSystem)
    typing.editorChanged(notes, restarted: true)
    #expect(!typing.hasAccessibilityTyping)
  }

  @Test func staleAnswersCannotAuthorizeTypingAfterCancellationOrLoss() {
    typing.editorChanged(notes, restarted: false)
    typing.activateAccessibilityField(display: 9, password: false)
    typing.cancelAccessibilityTyping()
    typing.applied(through: channel.sequence)
    #expect(!typing.hasAccessibilityTyping)
    typing.activateAccessibilityField(display: 9, password: false)
    typing.editorLost()
    typing.editorChanged(notes, restarted: false)
    typing.applied(through: channel.sequence)
    #expect(!typing.hasAccessibilityTyping)

    typing.editorLost()
    typing.rawPasswordChanged(true)
    typing.activateAccessibilityField(display: 9, password: true)
    typing.editorChanged(bank, restarted: false)
    typing.applied(through: channel.sequence)
    #expect(!typing.hasAccessibilityTyping)
    typing.channel = nil
    typing.activateAccessibilityField(display: 9, password: false)
    typing.channel = channel
    typing.editorChanged(notes, restarted: false)
    typing.applied(through: channel.sequence)
    #expect(!typing.hasAccessibilityTyping)
  }

  @Test func aSecondPressNeedsItsOwnEditorConfirmation() throws {
    typing.editorChanged(notes, restarted: false)
    typing.activateAccessibilityField(display: 9, password: false)
    let first = try #require(channel.questions.last)
    typing.activateAccessibilityField(display: 9, password: false)
    typing.applied(through: first)
    #expect(!typing.hasAccessibilityTyping)
    let second = try #require(channel.questions.last)
    #expect(second > first)
    typing.applied(through: second)
    #expect(typing.hasAccessibilityTyping)
  }

  @Test func losingTheFieldDropsHeldLettersAndQueuedEdits() throws {
    typing.editorChanged(notes, restarted: false)
    typing.activateAccessibilityField(display: 9, password: false)
    typing.applied(through: channel.sequence)
    try #require(typing.hasAccessibilityTyping)
    typing.insert("a", replacing: noRange)
    typing.post(KeyGate.Key(code: 15, isDown: true))
    typing.insert("late", replacing: noRange)
    var replayed = false
    let held = typing.hold(waits: true) { replayed = true }
    #expect(held)
    typing.editorLost()
    clock.advance(by: TextTyping.holdPatience + KeyGate.patience)
    typing.applied(through: channel.sequence)
    #expect(!replayed)
    #expect(channel.calls == [.commit("a", 0)])
    #expect(!typing.hasAccessibilityTyping)
  }

  @Test func clickingKeepsTheNormalOrderWhenAccessibilityStops() {
    typing.editorChanged(notes, restarted: false)
    typing.activateAccessibilityField(display: 9, password: false)
    typing.applied(through: channel.sequence)
    typing.clickedContent()
    typing.insert("a", replacing: noRange)
    var touches: [KeyGate.Touch] = []
    typing.postTouch = { touches.append($0) }
    let contact = TouchContact(id: 1, x: 0.5, y: 0.5)
    typing.post(.down(contact))
    typing.cancelAccessibilityTyping()
    #expect(touches.isEmpty)
    typing.applied(through: channel.sequence)
    #expect(touches == [.down(contact)])
    #expect(!typing.hasAccessibilityTyping)
  }
}
