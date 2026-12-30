import EngineClient
import Foundation
import Testing
import TestSupport

@testable import PlayerInput

@Suite("Keys and text in one order")
struct KeyGateTests {
  private func key(_ code: UInt16, _ isDown: Bool = true) -> KeyGate.Item {
    .key(KeyGate.Key(code: code, isDown: isDown))
  }
  private func text(_ text: String) -> KeyGate.Item {
    .operation(.commit(text, replacing: 0), closes: true)
  }

  @Test func keysPassWhileNoTextIsOutstanding() {
    let gate = Gate()
    gate.add(key(28))
    #expect(gate.drain() == [key(28)])
    gate.add(text("a"))
    #expect(gate.drain() == [text("a")])
    gate.applied(through: 1)
    gate.add(key(28, false))
    #expect(gate.drain() == [key(28, false)])
    #expect(!gate.isHolding)
  }

  @Test func aKeyWaitsForTheTextBeforeIt() {
    let gate = Gate()
    gate.add(text("a"))
    gate.add(text("b"))
    gate.add(key(28))
    // Keys leave in order, so the release waits behind the press.
    gate.add(key(28, false))
    #expect(gate.drain() == [text("a"), text("b")])
    #expect(gate.isHolding)
    gate.applied(through: 1)
    #expect(gate.drain().isEmpty)
    gate.applied(through: 2)
    #expect(gate.drain() == [key(28), key(28, false)])
    #expect(!gate.isHolding)
  }

  @Test func textWaitsBehindAKeyThatWaits() {
    let gate = Gate()
    gate.add(text("요"))
    // Return, then the next letter. The letter must not reach Android first.
    gate.add(key(28))
    gate.add(key(28, false))
    gate.add(text("a"))
    #expect(gate.drain() == [text("요")])
    gate.applied(through: 1)
    #expect(gate.drain() == [key(28), key(28, false), text("a")])
    // The letter names the keys that went before it.
    #expect(gate.named == [[], [28, -28]])
  }

  @Test func eachKeyWaitsOnlyForTextSentBeforeIt() {
    let gate = Gate()
    gate.add(text("a"))
    gate.add(key(28))
    gate.add(text("b"))
    gate.add(key(15))
    #expect(gate.drain() == [text("a")])
    gate.applied(through: 1)
    #expect(gate.drain() == [key(28), text("b")])
    #expect(gate.isHolding)
    // A late or repeated report changes nothing.
    gate.applied(through: 1)
    #expect(gate.drain().isEmpty)
    gate.applied(through: 2)
    #expect(gate.drain() == [key(15)])
  }

  @Test func modifiersNeitherWaitNorGetNamed() {
    let gate = Gate()
    gate.add(text("a"))
    // Shift, Option and Caps Lock do not change what text types.
    for code: UInt16 in [42, 54, 56, 100, 29, 97, 58, 125, 126] {
      gate.add(key(code))
      gate.add(key(code, false))
    }
    gate.add(text("A"))
    #expect(gate.drain().count == 20)
    #expect(gate.named == [[], []])
    // Behind a key that waits they keep their place, as keys do among themselves.
    gate.add(key(105))
    gate.add(key(42))
    #expect(gate.drain().isEmpty)
    gate.applied(through: 2)
    #expect(gate.drain() == [key(105), key(42)])
  }

  @Test func keysAreNamedOnlyWhileAnEditorHasInput() {
    let gate = Gate()
    gate.namingKeys = false
    gate.add(key(30))
    gate.add(key(30, false))
    _ = gate.drain()
    gate.namingKeys = true
    gate.add(key(14))
    gate.add(text("a"))
    _ = gate.drain()
    #expect(gate.named == [[14]])
    gate.applied(through: 1)
    // An editor that is gone takes the keys named for it along.
    gate.add(key(14, false))
    _ = gate.drain()
    gate.forgetKeys()
    gate.add(text("b"))
    _ = gate.drain()
    #expect(gate.named == [[14], []])
  }

  @Test func onlyTheNewestKeysAreNamedAndTheRestCounted() {
    let gate = Gate()
    for _ in 0..<20 {
      gate.add(key(14))
      gate.add(key(14, false))
    }
    gate.add(text("a"))
    _ = gate.drain()
    #expect(gate.named.last?.count == KeyGate.maxKeys)
    #expect(gate.named.last?.suffix(2) == [14, -14])
    #expect(gate.skipped == [40 - KeyGate.maxKeys])
    // The count starts over with each operation.
    gate.add(text("b"))
    _ = gate.drain()
    #expect(gate.skipped.last == 0)
  }

  @Test func givingUpSendsWhatWaitsAndStopsWaitingForThatText() {
    let gate = Gate()
    gate.add(text("a"))
    gate.add(key(28))
    gate.add(key(28, false))
    #expect(gate.drain() == [text("a")])
    gate.giveUp()
    #expect(gate.drain() == [key(28), key(28, false)])
    // The text may never be reported, so later keys must not wait for it.
    gate.add(key(1))
    #expect(gate.drain() == [key(1)])
    gate.add(text("b"))
    gate.add(key(1, false))
    #expect(gate.drain() == [text("b")])
    #expect(gate.isHolding)
  }

  /// The guest can hold text for its two waits, one after the other, with a busy app between
  /// them. `TextInputOrder.java` has the numbers. A key let go sooner overtakes that text.
  @Test func aKeyOutwaitsTheGuest() {
    let keyWait = Duration.milliseconds(100)
    let editorWait = Duration.milliseconds(250)
    #expect(KeyGate.patience > (keyWait + editorWait) * 2)
  }
}

@Suite("Waits while typing")
@MainActor
struct TypingWaitTests {
  private let channel = RecordingChannel()
  private let typing = TextTyping()
  private let keys = Recorder<KeyGate.Key>()
  private let clock = ManualClock()
  private let enterDown = KeyGate.Key(code: 28, isDown: true)
  private let enterUp = KeyGate.Key(code: 28, isDown: false)
  private let f1Down = KeyGate.Key(code: 59, isDown: true)
  private let f1Up = KeyGate.Key(code: 59, isDown: false)

  init() {
    typing.channel = channel
    typing.delay = clock.delay
    typing.postKey = { [keys] in keys.values.append($0) }
  }

  @Test func aKeyStopsWaitingWhenAndroidDoesNotAnswer() {
    typing.editorChanged(notes, restarted: false)
    typing.insert("a", replacing: noRange)
    typing.post(enterDown)
    #expect(keys.values.isEmpty)
    clock.advance(by: KeyGate.patience - .milliseconds(1))
    #expect(keys.values.isEmpty)
    clock.advance(by: .milliseconds(1))
    #expect(keys.values == [enterDown])
    // And the next key does not wait for the same text again.
    typing.post(enterUp)
    #expect(keys.values == [enterDown, enterUp])
  }

  @Test func givingUpOnTextSendsTheKeyAndThenTheTextBehindIt() {
    typing.editorChanged(notes, restarted: false)
    typing.insert("a", replacing: noRange)
    typing.post(enterDown)
    typing.insert("b", replacing: noRange)
    typing.post(enterUp)
    #expect(keys.values.isEmpty)
    // Android never answers. Each wait ends by itself.
    clock.advance(by: KeyGate.patience)
    #expect(keys.values == [enterDown])
    clock.advance(by: KeyGate.patience)
    #expect(keys.values == [enterDown, enterUp])
    #expect(channel.calls == [.commit("a", 0), .commit("b", 0)])
  }

  @Test(arguments: ["display", "accessibility", "editor"])
  func losingTheTargetDropsAWaitingTapAndPress(loss: String) throws {
    typing.editorChanged(notes, restarted: false)
    if loss != "display" {
      typing.activateAccessibilityField(display: notes.display, password: false)
      typing.applied(through: channel.sequence)
      try #require(typing.hasAccessibilityTyping)
    }
    typing.insert("a", replacing: noRange)
    typing.post(f1Down)
    typing.post(f1Up)
    typing.post(f1Down)
    #expect(keys.values.isEmpty)

    // InputView still holds the second press when it releases the keyboard.
    let release = { [weak typing, f1Up] in
      typing?.post(f1Up)
      typing?.releaseKeys()
    }
    typing.accessibilityTypingChanged = { enabled in if !enabled { release() } }
    switch loss {
    case "display":
      typing.discardPendingInput()
      release()
    case "accessibility": typing.cancelAccessibilityTyping()
    default: typing.editorLost()
    }
    clock.advance(by: KeyGate.patience)
    typing.applied(through: channel.sequence)
    #expect(keys.values.isEmpty)
    #expect(channel.keysBefore.isEmpty)

    typing.channel = nil
    typing.channel = RecordingChannel()
    typing.editorChanged(notes, restarted: false)
    typing.post(f1Down)
    typing.post(f1Up)
    #expect(keys.values == [f1Down, f1Up])
  }

  @Test(arguments: [false, true])
  func discardingARepeatStillReleasesTheOriginalPressOnce(queuedRelease: Bool) {
    typing.post(f1Down)
    typing.post(f1Down)
    typing.editorChanged(notes, restarted: false)
    typing.insert("a", replacing: noRange)
    typing.post(f1Down)
    if queuedRelease {
      typing.post(f1Up)
      typing.post(f1Down)
    }
    typing.discardPendingInput()
    #expect(keys.values == (queuedRelease ? [f1Down, f1Down, f1Up] : [f1Down, f1Down]))
    typing.post(f1Up)
    #expect(keys.values == [f1Down, f1Down, f1Up])
  }

  @Test(arguments: [false, true], [false, true])
  func aLateCaretMoveKeepsTheNewComposition(queued: Bool, cancel: Bool) {
    typing.editorChanged(notes, restarted: false)
    typing.insert("x", replacing: noRange)
    let moved = channel.sequence
    if queued {
      // Backspace waits for x and holds the composition behind it.
      typing.interrupt()
      typing.post(KeyGate.Key(code: 14, isDown: true))
    }
    typing.mark("ni", selection: NSRange(location: 0, length: 1), replacing: noRange)
    typing.displaced(through: moved, composing: false)
    typing.applied(through: moved)
    #expect(typing.composer.markedRange == NSRange(location: 0, length: 2))
    #expect(typing.composer.selectedRange == NSRange(location: 0, length: 1))
    if cancel {
      typing.mark("", selection: noRange, replacing: noRange)
    } else {
      typing.insert("你", replacing: noRange)
    }
    #expect(
      channel.calls == [.commit("x", 0), .compose("ni", 0..<1, 0), .commit(cancel ? "" : "你", 0)])
  }

  @Test func aClickWaitsForTheTextTypedBeforeIt() {
    let touches = Recorder<KeyGate.Touch>()
    typing.postTouch = { [touches] in touches.values.append($0) }
    typing.editorChanged(notes, restarted: false)
    let field = TouchContact(id: 1, x: 0.25, y: 0.5)
    // Nothing is on its way, so the click goes at once.
    typing.post(.down(field))
    typing.post(.up)
    #expect(touches.values == [.down(field), .up])

    // The letter belongs to the old field.
    typing.insert("a", replacing: noRange)
    typing.post(.down(field))
    typing.post(.up)
    #expect(touches.values.count == 2)
    typing.applied(through: 1)
    #expect(touches.values == [.down(field), .up, .down(field), .up])

    // A window that loses the keyboard holds nothing back.
    typing.insert("b", replacing: noRange)
    typing.post(.down(field))
    typing.releaseKeys()
    #expect(touches.values.last == .down(field))
  }

  /// The app uses this one. How long it takes is up to the Mac.
  @Test func realTimePasses() async throws {
    try await bounded { @MainActor in
      await withCheckedContinuation { done in
        _ = Delay.realTime.start(.milliseconds(1)) { done.resume() }
      }
    }
  }
}

final class Gate {
  private var gate = KeyGate()
  var namingKeys = true
  /// The keys and the count that each released operation carried.
  var named: [[Int]] = []
  var skipped: [Int] = []

  /// Operations get the numbers 1, 2, 3 as they leave, as a session would give them.
  private var sequence: UInt64 = 0

  var isHolding: Bool { gate.isHolding }
  func add(_ item: KeyGate.Item) { gate.add(item) }
  func applied(through sequence: UInt64) { gate.applied(through: sequence) }
  func giveUp() { gate.giveUp() }
  func forgetKeys() { gate.forgetKeys() }

  /// Everything that may go now, in order.
  func drain() -> [KeyGate.Item] {
    var items: [KeyGate.Item] = []
    while let next = gate.next(namingKeys: namingKeys) {
      items.append(next.item)
      if case .operation = next.item {
        named.append(next.keys)
        skipped.append(next.skipped)
        sequence += 1
        gate.sent(sequence)
      }
    }
    return items
  }
}
