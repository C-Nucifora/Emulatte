#if canImport(AppKit)
  import AppKit
  import Carbon.HIToolbox
  import Darwin
  import EngineClient
#endif
  import Foundation
  import Testing

  @testable import PlayerInput

#if canImport(AppKit)
  /// What AppKit sends for a key press that no key binding claims.
  private let noop = NSSelectorFromString("noop:")

  @Suite("Which key presses become text")
  struct TextKeyRoutingTests {
    private typealias Press = TextKeyRouter.Press
    private typealias State = TextKeyRouter.State

    private let editing = State(hasEditor: true)
    private let composing = State(hasEditor: true, isComposing: true)

    @Test(arguments: [
      kVK_ANSI_A, kVK_Space, kVK_Return, kVK_LeftArrow, kVK_Delete, kVK_Tab, kVK_Escape, kVK_F5,
    ])
    func withoutAnEditorEveryPressIsAKey(keyCode: Int) {
      for modifiers: NSEvent.ModifierFlags in [[], .shift, .option, .control] {
        let press = Press(keyCode: UInt16(keyCode), modifiers: modifiers)
        #expect(TextKeyRouter.route(press, State()) == .key)
        // Marked text cannot exist without an editor, but the guest may drop the editor first.
        #expect(TextKeyRouter.route(press, State(isComposing: true)) == .key)
      }
    }

    @Test(arguments: [
      kVK_ANSI_A, kVK_ANSI_1, kVK_ANSI_Semicolon, kVK_Space, kVK_ANSI_Keypad5, kVK_JIS_Yen,
      kVK_ISO_Section,
    ])
    func keysThatTypeGoToTheTextSystem(keyCode: Int) {
      // Option is how a Mac types é, ß and ¥. Caps Lock and the Fn flag ride along with keys.
      for modifiers: NSEvent.ModifierFlags in [
        [], .shift, .option, [.shift, .option], .capsLock, .numericPad,
      ] {
        let press = Press(keyCode: UInt16(keyCode), modifiers: modifiers)
        #expect(TextKeyRouter.route(press, editing) == .text)
      }
    }

    /// These come back as commands. They are offered first because the accent panel of a held
    /// key takes arrows, Return and Escape while no text is marked.
    @Test(arguments: [
      kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape, kVK_Delete, kVK_ForwardDelete,
      kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp,
      kVK_PageDown,
    ])
    func keysThatTypeNothingAreStillOffered(keyCode: Int) {
      let press = Press(keyCode: UInt16(keyCode), modifiers: [.function, .numericPad])
      #expect(TextKeyRouter.route(press, editing) == .text)
    }

    @Test func shortcutsAndFunctionKeysStayKeys() {
      for modifiers: NSEvent.ModifierFlags in [.control, .command, [.control, .shift]] {
        let press = Press(keyCode: UInt16(kVK_ANSI_A), modifiers: modifiers)
        #expect(TextKeyRouter.route(press, editing) == .key)
      }
      for keyCode in [kVK_F1, kVK_F5, kVK_F12, kVK_F13, kVK_F20] {
        let press = Press(keyCode: UInt16(keyCode), modifiers: .function)
        #expect(TextKeyRouter.route(press, editing) == .key)
      }
    }

    @Test func anInputMethodThatIsComposingGetsEveryKey() {
      // Japanese uses F6 to F10 and Control with letters on the text it has open.
      let presses = [
        Press(keyCode: UInt16(kVK_F7), modifiers: .function),
        Press(keyCode: UInt16(kVK_ANSI_K), modifiers: .control),
        Press(keyCode: UInt16(kVK_LeftArrow), modifiers: [.function, .numericPad]),
        Press(keyCode: UInt16(kVK_Return), modifiers: []),
        Press(keyCode: UInt16(kVK_Escape), modifiers: []),
        Press(keyCode: UInt16(kVK_Space), modifiers: [], isRepeat: true),
      ]
      for press in presses { #expect(TextKeyRouter.route(press, composing) == .text) }
    }

    @Test func aHeldKeyKeepsTheRouteOfItsPress() {
      let letter = Press(keyCode: UInt16(kVK_ANSI_W), modifiers: [], isRepeat: true)
      // Held since before the editor took input, as when a game opens its chat.
      var state = State(hasEditor: true, isHeldAsKey: true)
      #expect(TextKeyRouter.route(letter, state) == .key)
      state.isComposing = true
      #expect(TextKeyRouter.route(letter, state) == .key)
      // Pressed elsewhere: neither Android nor the text system saw it go down.
      #expect(TextKeyRouter.route(letter, editing) == .key)
      // Repeats of a typed letter keep typing, or open the accent panel.
      #expect(TextKeyRouter.route(letter, State(hasEditor: true, isHeldAsText: true)) == .text)
    }

    @Test func returnPerformsTheEditorsActionOnlyWhenPressedAlone() {
      let newline = #selector(NSResponder.insertNewline(_:))
      #expect(TextKeyRouter.command(newline, modifiers: [], editor: search) == .editorAction(3))
      #expect(
        TextKeyRouter.command(newline, modifiers: [.capsLock, .numericPad], editor: search)
          == .editorAction(3))
      for modifiers: NSEvent.ModifierFlags in [.shift, .option, .control] {
        #expect(TextKeyRouter.command(newline, modifiers: modifiers, editor: search) == .key)
      }
      // "Return where the editor wants a key."
      #expect(TextKeyRouter.command(newline, modifiers: [], editor: notes) == .key)
    }

    @Test(arguments: [
      #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveWordRight(_:)),
      #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.insertTab(_:)),
      #selector(NSResponder.cancelOperation(_:)), noop,
      #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)),
    ])
    func otherCommandsFromAKeyPressSendTheKey(selector: Selector) {
      #expect(TextKeyRouter.command(selector, modifiers: [], editor: search) == .key)
      #expect(TextKeyRouter.command(selector, modifiers: .option, editor: notes) == .key)
    }

    @Test func commandsWithoutAKeyPressBecomeAndroidKeys() {
      let newline = #selector(NSResponder.insertNewline(_:))
      #expect(TextKeyRouter.command(newline, modifiers: nil, editor: search) == .editorAction(3))
      #expect(TextKeyRouter.command(newline, modifiers: nil, editor: notes) == .androidKey(66))
      let expected: [(Selector, Int)] = [
        (#selector(NSResponder.deleteBackward(_:)), 67),
        (#selector(NSResponder.deleteForward(_:)), 112),
        (#selector(NSResponder.insertTab(_:)), 61),
        (#selector(NSResponder.cancelOperation(_:)), 111),
        (#selector(NSResponder.moveUp(_:)), 19), (#selector(NSResponder.moveDown(_:)), 20),
        (#selector(NSResponder.moveLeft(_:)), 21), (#selector(NSResponder.moveRight(_:)), 22),
        (#selector(NSResponder.moveToBeginningOfLine(_:)), 122),
        (#selector(NSResponder.moveToEndOfLine(_:)), 123),
      ]
      for (selector, code) in expected {
        #expect(TextKeyRouter.command(selector, modifiers: nil, editor: notes) == .androidKey(code))
      }
      // Nothing to press for these, and nothing to send.
      for selector in [noop, #selector(NSResponder.selectAll(_:))] {
        #expect(TextKeyRouter.command(selector, modifiers: nil, editor: notes) == .ignore)
      }
    }

    @Test func theEditorDecidesWhatReturnDoes() {
      func action(_ options: Int, custom: Int? = nil) -> Int? {
        TextInputEditor(
          display: 9, package: "", inputType: 1, imeOptions: options, customAction: custom,
          isPassword: false
        ).returnAction
      }
      // Go, search, send, next, done and previous.
      for id in 2...7 { #expect(action(id) == id) }
      // Unspecified and none: the app expects the key.
      #expect(action(0) == nil)
      #expect(action(1) == nil)
      // Other option bits, such as "no fullscreen", do not change the action.
      #expect(action(0x0200_0000 | 4) == 4)
      // Multi-line editors ask for no action, even if they also name one.
      #expect(action(0x4000_0000 | 4) == nil)
      #expect(action(0x4000_0000, custom: 99) == nil)
      // An editor that labels its own Return key.
      #expect(action(0, custom: 99) == 99)
      #expect(action(6, custom: 0x1000) == 0x1000)
    }
  }
#endif

  @Suite("Marked text")
  struct TextComposerTests {
    private typealias Edit = TextComposer.Edit

    private func range(_ location: Int, _ length: Int) -> NSRange {
      NSRange(location: location, length: length)
    }

    @Test func plainTypingAppendsAtTheCaret() {
      let composer = Document()
      #expect(composer.selectedRange == range(0, 0))
      #expect(composer.markedRange == noRange)
      #expect(!composer.hasMarkedText)
      #expect(composer.insert("h", replacing: noRange) == [.commit("h", replacing: 0)])
      #expect(composer.insert("i", replacing: noRange) == [.commit("i", replacing: 0)])
      #expect(composer.selectedRange == range(2, 0))
      #expect(composer.substring(in: range(0, 2))?.text == "hi")
      #expect(composer.insert("", replacing: noRange).isEmpty)
    }

    @Test func aDeadKeyMarksTheAccentThenCommitsTheLetter() {
      let composer = Document()
      #expect(
        composer.mark("´", selection: range(1, 0), replacing: noRange)
          == [.compose("´", selection: 1..<1, replacing: 0)])
      #expect(composer.hasMarkedText)
      #expect(composer.markedRange == range(0, 1))
      #expect(composer.selectedRange == range(1, 0))
      #expect(composer.insert("é", replacing: noRange) == [.commit("é", replacing: 0)])
      #expect(!composer.hasMarkedText)
      #expect(composer.selectedRange == range(1, 0))
    }

    @Test func pressAndHoldReplacesTheLetterJustTyped() {
      let composer = Document()
      _ = composer.insert("caf", replacing: noRange)
      _ = composer.insert("e", replacing: noRange)
      // The accent panel replaces the character before the caret.
      #expect(composer.insert("é", replacing: range(3, 1)) == [.commit("é", replacing: 1)])
      #expect(composer.substring(in: range(0, 10))?.text == "café")
      #expect(composer.selectedRange == range(4, 0))
    }

    @Test func aCompositionGrowsInPlaceAndCommits() {
      let composer = Document()
      _ = composer.insert("我", replacing: noRange)
      #expect(
        composer.mark("n", selection: range(1, 0), replacing: noRange)
          == [.compose("n", selection: 1..<1, replacing: 0)])
      #expect(
        composer.mark("ni hao", selection: range(6, 0), replacing: noRange)
          == [.compose("ni hao", selection: 6..<6, replacing: 0)])
      #expect(composer.markedRange == range(1, 6))
      #expect(composer.selectedRange == range(7, 0))
      // Input methods read back what they marked.
      #expect(composer.substring(in: range(1, 6))?.text == "ni hao")
      // Committing by its own range is the same as committing in place.
      let committed = composer.insert("你好", replacing: range(1, 6))
      #expect(committed == [.commit("你好", replacing: 0)])
      #expect(composer.substring(in: range(0, 3))?.text == "我你好")
      #expect(composer.markedRange == noRange)
    }

    @Test func theSelectedClauseAndACaretInsideAreKept() {
      let composer = Document()
      // Japanese marks the clause it is converting.
      #expect(
        composer.mark("にほんご", selection: range(0, 2), replacing: noRange)
          == [.compose("にほんご", selection: 0..<2, replacing: 0)])
      #expect(composer.selectedRange == range(0, 2))
      // Pinyin lets the caret move back into the letters.
      #expect(
        composer.mark("nihao", selection: range(2, 0), replacing: noRange)
          == [.compose("nihao", selection: 2..<2, replacing: 0)])
      #expect(composer.selectedRange == range(2, 0))
      // A selection outside the text is cut down to it.
      #expect(
        composer.mark("ab", selection: range(1, 9), replacing: noRange)
          == [.compose("ab", selection: 1..<2, replacing: 0)])
      #expect(
        composer.mark("ab", selection: noRange, replacing: noRange)
          == [.compose("ab", selection: 2..<2, replacing: 0)])
    }

    @Test func emptyMarkedTextCancelsTheComposition() {
      let composer = Document()
      _ = composer.insert("a", replacing: noRange)
      _ = composer.mark("xyz", selection: range(3, 0), replacing: noRange)
      #expect(
        composer.mark("", selection: range(0, 0), replacing: noRange)
          == [.commit("", replacing: 0)])
      #expect(!composer.hasMarkedText)
      #expect(composer.selectedRange == range(1, 0))
      // Inserting nothing over the marked text does the same.
      _ = composer.mark("xyz", selection: range(3, 0), replacing: noRange)
      #expect(composer.insert("", replacing: noRange) == [.commit("", replacing: 0)])
      #expect(composer.substring(in: range(0, 9))?.text == "a")
    }

    @Test func unmarkingKeepsTheText() {
      let composer = Document()
      _ = composer.mark("ni", selection: range(2, 0), replacing: noRange)
      #expect(composer.unmark() == [.finish(suffix: false)])
      #expect(!composer.hasMarkedText)
      #expect(composer.selectedRange == range(2, 0))
      #expect(composer.unmark().isEmpty)

      // With the caret inside, only the part before it stays before the caret.
      _ = composer.mark("hao", selection: range(1, 0), replacing: noRange)
      #expect(composer.unmark() == [.finish(suffix: false)])
      #expect(composer.selectedRange == range(3, 0))
      #expect(composer.substring(in: range(0, 9))?.text == "nih")
    }

    @Test func anEditorThatStartsOverKeepsTheTextItself() {
      let composer = Document()
      _ = composer.mark("ni", selection: range(2, 0), replacing: noRange)
      #expect(composer.abandonMarkedText() == [.finish(suffix: false)])
      #expect(!composer.hasMarkedText)
      #expect(composer.substring(in: range(0, 9))?.text == "ni")
    }

    @Test func anInputMethodCanReopenWhatItJustCommitted() {
      let composer = Document()
      _ = composer.insert("가", replacing: noRange)
      _ = composer.insert("한", replacing: noRange)
      // Korean takes the last syllable apart again when you delete into it.
      #expect(
        composer.mark("하", selection: range(1, 0), replacing: range(1, 1))
          == [.compose("하", selection: 1..<1, replacing: 1)])
      #expect(composer.markedRange == range(1, 1))
      #expect(composer.insert("하", replacing: noRange) == [.commit("하", replacing: 0)])
      #expect(composer.substring(in: range(0, 9))?.text == "가하")
    }

    @Test func replacingEarlierTypingRewritesWhatFollows() {
      let composer = Document()
      _ = composer.insert("their cat", replacing: noRange)
      // Dictation corrects a word it heard earlier. Android can only delete back from the caret.
      #expect(
        composer.insert("there", replacing: range(0, 5))
          == [.commit("there cat", replacing: 9)])
      #expect(composer.substring(in: range(0, 20))?.text == "there cat")
      #expect(composer.selectedRange == range(9, 0))
      // Deleting is replacing with nothing.
      #expect(composer.insert("", replacing: range(5, 4)) == [.delete(4)])
      #expect(composer.insert("", replacing: range(0, 2)) == [.commit("ere", replacing: 5)])
      #expect(composer.substring(in: range(0, 20))?.text == "ere")
    }

    @Test func aCompositionInsideTheTypingPutsTheRestBackAfterwards() {
      let composer = Document()
      _ = composer.insert("abcd", replacing: noRange)
      #expect(
        composer.mark("X", selection: range(1, 0), replacing: range(1, 1))
          == [.compose("X", selection: 1..<1, replacing: 3)])
      // macOS still sees the rest of the document after the marked text.
      #expect(composer.substring(in: range(0, 9))?.text == "aXcd")
      #expect(composer.markedRange == range(1, 1))
      #expect(composer.insert("Y", replacing: noRange) == [.commit("Ycd", replacing: 0)])
      #expect(composer.substring(in: range(0, 9))?.text == "aYcd")
      #expect(composer.selectedRange == range(4, 0))

      // Unmarking puts the caret at the end first, so the rest goes after the whole text.
      _ = composer.mark("pq", selection: range(1, 0), replacing: range(1, 1))
      #expect(
        composer.unmark() == [
          .compose("pq", selection: 2..<2, replacing: 0), .finish(suffix: true),
          .commit("cd", replacing: 0),
        ])
      #expect(composer.substring(in: range(0, 9))?.text == "apqcd")
    }

    @Test func aDifferentRangeEndsTheOpenCompositionFirst() {
      let composer = Document()
      _ = composer.insert("ab", replacing: noRange)
      _ = composer.mark("cd", selection: range(2, 0), replacing: noRange)
      #expect(
        composer.insert("X", replacing: range(0, 1))
          == [.finish(suffix: false), .commit("Xbcd", replacing: 4)])
      #expect(composer.substring(in: range(0, 9))?.text == "Xbcd")
      _ = composer.mark("e", selection: range(1, 0), replacing: noRange)
      #expect(
        composer.mark("f", selection: range(1, 0), replacing: range(3, 1))
          == [.finish(suffix: false), .compose("f", selection: 1..<1, replacing: 2)])
      #expect(composer.substring(in: range(0, 9))?.text == "Xbcfe")
    }

    @Test func rangesBeyondWhatWasTypedTouchNothingElse() {
      let composer = Document()
      _ = composer.insert("ab", replacing: noRange)
      // Text that was in the Android editor before is not in the document.
      #expect(composer.insert("c", replacing: range(7, 3)) == [.commit("c", replacing: 0)])
      #expect(composer.insert("d", replacing: range(1, 99)) == [.commit("d", replacing: 2)])
      #expect(composer.substring(in: range(0, 9))?.text == "ad")
      #expect(composer.insert("e", replacing: range(2, 0)) == [.commit("e", replacing: 0)])
      #expect(
        composer.insert("f", replacing: NSRange(location: 1, length: .max))
          == [.commit("f", replacing: 2)])
    }

    @Test func surrogatePairsStayWhole() {
      let composer = Document()
      _ = composer.insert("a👍b", replacing: noRange)
      #expect(composer.selectedRange == range(4, 0))
      // Half an emoji cannot be replaced. The other half goes with it.
      #expect(composer.insert("x", replacing: range(2, 1)) == [.commit("xb", replacing: 3)])
      #expect(composer.substring(in: range(0, 9))?.text == "axb")
      _ = composer.insert("👍", replacing: noRange)
      let half = composer.substring(in: range(3, 1))
      #expect(half?.text == "👍")
      #expect(half?.range == range(3, 2))
    }

    @Test func substringsStayInsideTheDocument() {
      let composer = Document()
      _ = composer.insert("abc", replacing: noRange)
      #expect(composer.substring(in: range(1, 1))?.text == "b")
      #expect(composer.substring(in: range(1, 99))?.range == range(1, 2))
      #expect(composer.substring(in: range(3, 0))?.text == "")
      #expect(composer.substring(in: range(4, 1)) == nil)
      #expect(composer.substring(in: noRange) == nil)
      #expect(composer.substring(in: NSRange(location: 0, length: .max))?.text == "abc")
    }

    @Test func aMovedCaretDropsOnlyWhatWasTypedBeforeIt() {
      let composer = Document()
      _ = composer.insert("ab", replacing: noRange)
      composer.sent(through: 4)
      _ = composer.insert("cd", replacing: noRange)
      composer.sent(through: 5)
      // Android reports the move after operation 4. Operation 5 went in at the new caret.
      composer.displaced(through: 4)
      #expect(composer.selectedRange == range(2, 0))
      #expect(composer.substring(in: range(0, 9))?.text == "cd")
      #expect(composer.insert("X", replacing: range(0, 1)) == [.commit("Xd", replacing: 2)])
      composer.sent(through: 6)
      composer.displaced(through: 9)
      #expect(composer.selectedRange == range(0, 0))
      // An old report changes nothing.
      _ = composer.insert("e", replacing: noRange)
      composer.sent(through: 12)
      composer.displaced(through: 11)
      #expect(composer.substring(in: range(0, 9))?.text == "e")
    }

    @Test func typingNotYetSentIsNeverDropped() {
      let composer = Document()
      _ = composer.insert("ab", replacing: noRange)
      composer.displaced(through: .max)
      #expect(composer.substring(in: range(0, 9))?.text == "ab")
    }

    @Test func forgettingLeavesNothingToReplace() {
      let composer = Document()
      _ = composer.insert("e", replacing: noRange)
      composer.forget()
      #expect(composer.selectedRange == range(0, 0))
      // The accent panel still asks for the old range. Nothing may be deleted for it.
      #expect(composer.insert("é", replacing: range(0, 1)) == [.commit("é", replacing: 0)])
    }

    @Test func oldTypingIsDroppedInWholeOperations() {
      let composer = Document()
      let line = String(repeating: "x", count: 1_000)
      for number in 1...6 {
        _ = composer.insert(line, replacing: noRange)
        composer.sent(through: UInt64(number))
      }
      #expect(composer.selectedRange == range(4_000, 0))
      #expect(TextComposer.limit == 4_096)
    }

    @Test func oneLongInsertionIsSentWholeAndRememberedUpToTheLimit() {
      let composer = Document()
      let text = "ab" + String(repeating: "x", count: 4_095)
      // Android gets all of it. Only what the Mac remembers is cut, from the front.
      #expect(composer.insert(text, replacing: noRange) == [.commit(text, replacing: 0)])
      #expect(composer.selectedRange == range(4_096, 0))
      #expect(composer.substring(in: range(0, 2))?.text == "bx")
    }

    @Test(arguments: ["\u{1F600}", "e\u{301}", "\u{1F1E6}\u{1F1FA}"])
    func theCutNeverSplitsACharacter(character: String) {
      let composer = Document()
      // The limit falls inside the first character, so all of it goes.
      let rest = String(repeating: "x", count: TextComposer.limit - 1)
      _ = composer.insert(character + rest, replacing: noRange)
      #expect(composer.selectedRange == range(TextComposer.limit - 1, 0))
      #expect(composer.substring(in: range(0, .max))?.text == rest)
    }

    @Test func aTrimmedInsertionIsStillForgottenWhenTheCaretMoves() {
      let composer = Document()
      _ = composer.insert("old", replacing: noRange)
      composer.sent(through: 1)
      _ = composer.insert(String(repeating: "x", count: 5_000), replacing: noRange)
      composer.sent(through: 2)
      _ = composer.insert("new", replacing: noRange)
      composer.sent(through: 3)
      #expect(composer.selectedRange.location <= TextComposer.limit)
      composer.displaced(through: 2)
      #expect(composer.substring(in: range(0, .max))?.text == "new")
    }

    @Test func aCharacterLongerThanTheLimitLeavesNothingBehind() {
      let composer = Document()
      _ = composer.insert("e" + String(repeating: "\u{301}", count: 5_000), replacing: noRange)
      #expect(composer.selectedRange == range(0, 0))
      _ = composer.insert("a", replacing: noRange)
      #expect(composer.substring(in: range(0, .max))?.text == "a")
    }
  }

#if canImport(AppKit)
  @Suite("Typing into an Android editor")
  @MainActor
  struct TextTypingTests {
    private let channel = RecordingChannel()
    private let typing = TextTyping()
    private let keys = Recorder<KeyGate.Key>()
    private let discards = Recorder<Bool>()

    init() {
      typing.channel = channel
      typing.postKey = { [keys] in keys.values.append($0) }
      typing.discardMarkedText = { [discards] in discards.values.append(true) }
    }

    private let enterDown = KeyGate.Key(code: 28, isDown: true)
    private let enterUp = KeyGate.Key(code: 28, isDown: false)

    @Test func withoutAnEditorNothingIsTypedAndCommandsStayKeys() {
      #expect(!typing.hasEditor)
      typing.insert("a", replacing: noRange)
      typing.mark("b", selection: NSRange(location: 1, length: 0), replacing: noRange)
      typing.press = TextTyping.Press(modifiers: [])
      typing.command(#selector(NSResponder.insertNewline(_:)))
      #expect(typing.press?.wantsKey == true)
      #expect(channel.calls.isEmpty)
      // Keys go straight to the engine.
      typing.post(enterDown)
      #expect(keys.values == [enterDown])
    }

    @Test func anEditorAloneIsNotEnoughWithoutTheGuest() {
      typing.channel = nil
      typing.editorChanged(notes, restarted: false)
      #expect(!typing.hasEditor)
    }

    @Test func typingADeadKeyAndAHeldAccent() {
      typing.editorChanged(notes, restarted: false)
      #expect(typing.hasEditor)
      typing.insert("caf", replacing: noRange)
      typing.mark("´", selection: NSRange(location: 1, length: 0), replacing: noRange)
      #expect(typing.isComposing)
      typing.insert("é", replacing: noRange)
      typing.insert("e", replacing: noRange)
      typing.insert("ë", replacing: NSRange(location: 4, length: 1))
      #expect(
        channel.calls == [
          .commit("caf", 0), .compose("´", 1..<1, 0), .commit("é", 0), .commit("e", 0),
          .commit("ë", 1),
        ])
      #expect(!typing.isComposing)
    }

    @Test func returnAfterAnOpenSyllableWaitsForTheSyllable() {
      typing.editorChanged(notes, restarted: false)
      typing.mark("요", selection: NSRange(location: 1, length: 0), replacing: noRange)
      // One press of Return: the input method commits, then hands the key back.
      typing.press = TextTyping.Press(modifiers: [])
      typing.insert("요", replacing: noRange)
      typing.command(#selector(NSResponder.insertNewline(_:)))
      #expect(typing.press?.wantsKey == true)
      typing.press = nil
      typing.post(enterDown)
      typing.post(enterUp)
      #expect(keys.values.isEmpty)
      typing.applied(through: 1)
      #expect(keys.values.isEmpty)
      typing.applied(through: 2)
      #expect(keys.values == [enterDown, enterUp])
      #expect(channel.calls == [.compose("요", 1..<1, 0), .commit("요", 0)])
    }

    @Test func textTypedBehindAWaitingKeyGoesAfterItAndNamesIt() {
      typing.editorChanged(notes, restarted: false)
      typing.insert("a", replacing: noRange)
      typing.post(enterDown)
      typing.post(enterUp)
      // The next letter must not reach Android before Return does.
      typing.insert("b", replacing: noRange)
      #expect(channel.calls == [.commit("a", 0)])
      #expect(keys.values.isEmpty)
      typing.applied(through: 1)
      #expect(keys.values == [enterDown, enterUp])
      #expect(channel.calls == [.commit("a", 0), .commit("b", 0)])
      // The guest lets Return pass before it types the letter. The question that follows the
      // press of Return names the press.
      #expect(channel.questions == [2])
      #expect(channel.keysBefore == [2: [28], 3: [-28]])
      // Both letters still count as typed, for a later replacement.
      #expect(typing.composer.selectedRange.location == 2)
    }

    @Test func aKeyThatWentWithoutAnEditorIsNotNamed() {
      typing.post(KeyGate.Key(code: 30, isDown: true))
      typing.editorChanged(notes, restarted: false)
      typing.post(KeyGate.Key(code: 30, isDown: false))
      // Shift is a modifier and waits for nothing.
      typing.post(KeyGate.Key(code: 42, isDown: true))
      typing.insert("A", replacing: noRange)
      typing.post(KeyGate.Key(code: 42, isDown: false))
      #expect(channel.keysBefore == [1: [-30]])
      #expect(keys.values.count == 4)
      // A new editor in the same window keeps the keys, as after Tab. Losing the editor
      // drops them.
      typing.applied(through: 2)
      typing.post(KeyGate.Key(code: 14, isDown: true))
      typing.editorChanged(search, restarted: false)
      typing.insert("b", replacing: noRange)
      typing.applied(through: 3)
      typing.post(KeyGate.Key(code: 14, isDown: false))
      typing.editorLost()
      typing.editorChanged(notes, restarted: false)
      typing.insert("c", replacing: noRange)
      #expect(channel.keysBefore == [1: [-30], 3: [14]])
    }

    @Test func returnSearchesWhereTheEditorSaysSo() {
      typing.editorChanged(search, restarted: false)
      typing.insert("cats", replacing: noRange)
      typing.press = TextTyping.Press(modifiers: [])
      typing.command(#selector(NSResponder.insertNewline(_:)))
      #expect(typing.press?.wantsKey == false)
      #expect(channel.calls == [.commit("cats", 0), .action(3)])
      // The action may have cleared the field, so the typing no longer counts.
      #expect(typing.composer.selectedRange.location == 0)
    }

    @Test func aCommandEndsTheCompositionBeforeItActs() {
      typing.editorChanged(search, restarted: false)
      typing.mark("ne", selection: NSRange(location: 2, length: 0), replacing: noRange)
      typing.press = TextTyping.Press(modifiers: [])
      typing.command(#selector(NSResponder.insertNewline(_:)))
      #expect(channel.calls == [.compose("ne", 2..<2, 0), .finish, .action(3)])
      #expect(discards.values.count == 1)
      #expect(!typing.isComposing)
    }

    @Test func dictationsNewLineAndDeleteArriveWithoutAKeyPress() {
      typing.editorChanged(notes, restarted: false)
      typing.insert("Hello", replacing: noRange)
      typing.insert("\n", replacing: noRange)
      typing.command(#selector(NSResponder.deleteBackward(_:)))
      typing.command(noop)
      #expect(channel.calls == [.commit("Hello", 0), .key(66, 0), .key(67, 0)])

      typing.editorChanged(search, restarted: false)
      typing.insert("\r", replacing: noRange)
      #expect(channel.calls.last == .action(3))
      // Several lines at once are text.
      typing.editorChanged(notes, restarted: false)
      typing.insert("a\nb", replacing: noRange)
      #expect(channel.calls.last == .commit("a\nb", 0))
    }

    @Test func appKitsPrivateKeyCodesAreKeysNotText() {
      typing.editorChanged(notes, restarted: false)
      typing.press = TextTyping.Press(modifiers: [])
      typing.insert("\u{F727}", replacing: noRange)
      #expect(typing.press?.wantsKey == true)
      #expect(channel.calls.isEmpty)
    }

    @Test func aClickKeepsTheOpenTextAndForgetsTheTyping() {
      typing.editorChanged(notes, restarted: false)
      typing.insert("a", replacing: noRange)
      typing.mark("ni", selection: NSRange(location: 2, length: 0), replacing: noRange)
      typing.interrupt()
      #expect(channel.calls == [.commit("a", 0), .compose("ni", 2..<2, 0), .finish])
      #expect(discards.values.count == 1)
      #expect(typing.composer.selectedRange == NSRange(location: 0, length: 0))
      // Nothing more to end or forget.
      typing.interrupt()
      #expect(channel.calls.count == 3)
    }

    @Test func anInputMethodThatCommitsWhenToldToDropItsTextIsIgnored() {
      typing.editorChanged(notes, restarted: false)
      typing.mark("ni", selection: NSRange(location: 2, length: 0), replacing: noRange)
      // Some input methods answer by committing. A new editor may have input by then.
      typing.discardMarkedText = { [typing] in
        typing.insert("你", replacing: noRange)
        typing.unmark()
        typing.command(#selector(NSResponder.insertNewline(_:)))
      }
      typing.editorChanged(search, restarted: false)
      #expect(channel.calls == [.compose("ni", 2..<2, 0), .finish])
      #expect(!typing.isComposing)
      #expect(typing.composer.selectedRange.location == 0)

      // After a click the open text stays in Android as it was last composed.
      typing.mark("ha", selection: NSRange(location: 2, length: 0), replacing: noRange)
      typing.interrupt()
      #expect(channel.calls.suffix(2) == [.compose("ha", 2..<2, 0), .finish])
    }

    /// Tab, then a letter at once. The guest types the letter into the next field, and only
    /// then does the Mac hear of that field. Left open, the letter would be replaced.
    @Test func openTextThatFollowsAKeyIntoTheNextFieldIsKeptThere() {
      typing.editorChanged(notes, restarted: false)
      typing.post(KeyGate.Key(code: 15, isDown: true))
      typing.mark("n", selection: NSRange(location: 1, length: 0), replacing: noRange)
      typing.editorChanged(search, restarted: false)
      typing.mark("i", selection: NSRange(location: 1, length: 0), replacing: noRange)
      #expect(channel.calls == [.compose("n", 1..<1, 0), .finish, .compose("i", 1..<1, 0)])

      // The same when the editor starts over, and when the next field takes a password.
      typing.editorChanged(search, restarted: true)
      #expect(channel.calls.last == .finish)
      typing.mark("p", selection: NSRange(location: 1, length: 0), replacing: noRange)
      typing.editorChanged(bank, restarted: false)
      typing.type("w")
      #expect(channel.calls.suffix(3) == [.compose("p", 1..<1, 0), .finish, .commit("w", 0)])

      // Without open text a new editor gets nothing.
      typing.editorChanged(notes, restarted: false)
      #expect(channel.calls.last == .commit("w", 0))
    }

    @Test func losingTheEditorDropsEverythingAndSendsHeldKeys() {
      var changes = 0
      typing.editorPresenceChanged = { changes += 1 }
      typing.editorChanged(notes, restarted: false)
      #expect(changes == 1)
      typing.caretMoved(to: TextCaret(rect: .zero, displaySize: CGSize(width: 1, height: 1)))
      typing.mark("ni", selection: NSRange(location: 2, length: 0), replacing: noRange)
      typing.post(enterDown)
      #expect(keys.values.isEmpty)
      typing.editorLost()
      #expect(changes == 2)
      #expect(!typing.hasEditor)
      #expect(!typing.isComposing)
      #expect(typing.caret == nil)
      #expect(discards.values.count == 1)
      #expect(keys.values == [enterDown])
      // Android ends the composition itself when its editor loses input.
      #expect(channel.calls == [.compose("ni", 2..<2, 0)])
      typing.editorLost()
      #expect(changes == 2)
    }

    @Test func removingTheChannelCountsAsLosingTheEditor() {
      typing.editorChanged(notes, restarted: false)
      typing.channel = nil
      #expect(typing.editor == nil)
    }

    @Test func aNewEditorStartsCleanAndARestartKeepsTheTyping() {
      typing.editorChanged(notes, restarted: false)
      typing.insert("ab", replacing: noRange)
      typing.mark("c", selection: NSRange(location: 1, length: 0), replacing: noRange)
      let caret = TextCaret(
        rect: CGRect(x: 1, y: 2, width: 0, height: 3), displaySize: CGSize(width: 9, height: 9))
      typing.caretMoved(to: caret)

      typing.editorChanged(notes, restarted: true)
      #expect(discards.values.count == 1)
      #expect(!typing.isComposing)
      #expect(typing.composer.substring(in: NSRange(location: 0, length: 9))?.text == "abc")
      #expect(typing.caret == caret)

      typing.editorChanged(search, restarted: false)
      #expect(typing.composer.selectedRange.location == 0)
      #expect(typing.caret == nil)
      #expect(typing.editor == search)
      // The first report for a display is never a restart of anything.
      let fresh = TextTyping()
      fresh.channel = channel
      fresh.editorChanged(notes, restarted: true)
      #expect(fresh.hasEditor)
    }

    @Test func aCaretThatAndroidMovedDropsEarlierTyping() {
      typing.editorChanged(notes, restarted: false)
      typing.insert("ab", replacing: noRange)
      typing.insert("cd", replacing: noRange)
      typing.displaced(through: 1, composing: false)
      #expect(typing.composer.substring(in: NSRange(location: 0, length: 9))?.text == "cd")
      #expect(discards.values.isEmpty)
    }

    @Test func onlyTheOriginalFieldReceivesTheRestOfAWord() {
      for change in ["restart", "moved", "replacement", "unmark"] {
        typing.editorChanged(notes, restarted: false)
        typing.insert("abcd", replacing: noRange)
        typing.mark("pq", selection: NSRange(location: 1, length: 0),
          replacing: NSRange(location: 1, length: 1))
        let start = channel.calls.count
        switch change {
        case "restart": typing.editorChanged(notes, restarted: true)
        case "moved": typing.displaced(through: channel.sequence, composing: false)
        case "replacement": typing.editorChanged(search, restarted: false)
        default: typing.unmark()
        }
        let sent = Array(channel.calls.dropFirst(start))
        if change == "replacement" {
          #expect(sent == [.finish])
        } else {
          let caret: [RecordingChannel.Call] = change == "unmark" ? [.compose("pq", 2..<2, 0)] : []
          #expect(sent == caret + [.finishBeforeSuffix, .commit("cd", 0)])
        }
      }
    }

    @Test func aCompositionEndsOnlyIfAndroidLostItsText() {
      typing.editorChanged(notes, restarted: false)
      typing.mark("ni", selection: NSRange(location: 2, length: 0), replacing: noRange)
      typing.displaced(through: 1, composing: true)
      #expect(typing.isComposing)
      typing.displaced(through: 1, composing: false)
      #expect(!typing.isComposing)
      #expect(discards.values.count == 1)
      #expect(channel.calls == [.compose("ni", 2..<2, 0), .finish])
      #expect(typing.composer.selectedRange.location == 0)
    }

    @Test func aGuestThatHasGoneAwayLeavesNothingBehind() {
      typing.editorChanged(notes, restarted: false)
      channel.isConnected = false
      typing.insert("a", replacing: noRange)
      #expect(typing.composer.selectedRange.location == 0)
      // No text went out, so no key waits.
      typing.post(enterDown)
      #expect(keys.values == [enterDown])
    }

    @Test func longTextIsSentInPiecesThatKeepCharactersWhole() {
      #expect(TextTyping.pieces(of: "abc") == ["abc"])
      #expect(TextTyping.pieces(of: "") == [""])
      #expect(TextTyping.pieces(of: "abcde", limit: 2) == ["ab", "cd", "e"])
      // The flag is four UTF-16 units and the family eleven. Neither is cut.
      #expect(TextTyping.pieces(of: "a🇦🇺b", limit: 4) == ["a", "🇦🇺", "b"])
      #expect(TextTyping.pieces(of: "👨‍👩‍👧x", limit: 4) == ["👨‍👩‍👧", "x"])

      typing.editorChanged(notes, restarted: false)
      let long = String(repeating: "é", count: AndroidText.maxText + 5)
      typing.insert("e", replacing: noRange)
      typing.insert(long, replacing: NSRange(location: 0, length: 1))
      #expect(
        channel.calls == [
          .commit("e", 0),
          .commit(String(repeating: "é", count: AndroidText.maxText), 1),
          .commit("ééééé", 0),
        ])
      typing.mark(long, selection: noRange, replacing: noRange)
      #expect(
        channel.calls.last
          == .compose(
            String(repeating: "é", count: AndroidText.maxText),
            AndroidText.maxText..<AndroidText.maxText, 0))
    }

    @Test func onlyTheKeyboardTypesIntoAPasswordField() {
      typing.editorChanged(bank, restarted: false)
      #expect(typing.hasEditor)
      #expect(!typing.usesTextSystem)
      // What the keyboard layout typed goes straight to Android.
      typing.type("pä")
      #expect(channel.calls == [.commit("pä", 0)])
      // Nothing of it is kept, so nothing can ask for it back or replace it.
      #expect(typing.composer.substring(in: NSRange(location: 0, length: 99))?.text == "")
      #expect(typing.composer.selectedRange.location == 0)

      // An input method, the emoji picker and dictation have no way in.
      typing.mark("ni", selection: NSRange(location: 2, length: 0), replacing: noRange)
      typing.insert("你", replacing: noRange)
      typing.insert("\n", replacing: noRange)
      typing.command(#selector(NSResponder.deleteBackward(_:)))
      #expect(channel.calls == [.commit("pä", 0)])
      #expect(!typing.isComposing)

      // Return pressed on the keyboard still does what the editor says.
      typing.press = TextTyping.Press(modifiers: [])
      typing.command(#selector(NSResponder.insertNewline(_:)))
      #expect(channel.calls.last == .action(6))
    }

    @Test func theTextSystemComesAndGoesWithThePasswordField() {
      let changes = Recorder<Bool>()
      typing.editorPresenceChanged = { [typing] in changes.values.append(typing.usesTextSystem) }
      typing.editorChanged(notes, restarted: false)
      typing.editorChanged(search, restarted: false)
      typing.editorChanged(bank, restarted: false)
      typing.editorChanged(bank, restarted: true)
      typing.editorLost()
      typing.editorChanged(bank, restarted: false)
      typing.editorChanged(notes, restarted: false)
      typing.editorLost()
      #expect(changes.values == [true, false, true, false])
    }

    @Test func aPasswordDropsTextThatAnInputMethodHadOpen() {
      typing.editorChanged(notes, restarted: false)
      typing.mark("ni", selection: NSRange(location: 2, length: 0), replacing: noRange)
      typing.editorChanged(bank, restarted: false)
      #expect(discards.values.count == 1)
      #expect(!typing.isComposing)
    }

    @Test func longPasswordTextStillFitsTheGuestsLimit() {
      typing.editorChanged(bank, restarted: false)
      typing.type(String(repeating: "x", count: AndroidText.maxText + 1))
      #expect(channel.calls.count == 2)
    }
  }

  @Suite("Where the caret is")
  struct TextCaretTests {
    private let video = CGRect(x: 10, y: 20, width: 100, height: 200)
    private let display = CGSize(width: 1_000, height: 2_000)

    @Test func theCaretScalesAndFlipsIntoTheView() {
      let caret = TextCaret(
        rect: CGRect(x: 500, y: 1_000, width: 0, height: 40), displaySize: display)
      // Android counts down from the top. AppKit counts up from the bottom.
      #expect(caret.rect(in: video) == CGRect(x: 60, y: 116, width: 0, height: 4))
      let corner = TextCaret(rect: CGRect(x: 0, y: 0, width: 10, height: 20), displaySize: display)
      #expect(corner.rect(in: video) == CGRect(x: 10, y: 218, width: 1, height: 2))
    }

    @Test func aCaretOutOfSightStaysAtTheNearestEdge() {
      let below = TextCaret(
        rect: CGRect(x: 2_000, y: 3_000, width: 0, height: 40), displaySize: display)
      #expect(below.rect(in: video) == CGRect(x: 110, y: 20, width: 0, height: 0))
      let above = TextCaret(
        rect: CGRect(x: -50, y: -100, width: 0, height: 40), displaySize: display)
      #expect(above.rect(in: video) == CGRect(x: 10, y: 220, width: 0, height: 0))
    }

    @Test func aCaretThatCannotBePlacedIsNoCaret() {
      let rect = CGRect(x: 1, y: 1, width: 0, height: 1)
      #expect(TextCaret(rect: rect, displaySize: .zero).rect(in: video) == nil)
      #expect(TextCaret(rect: rect, displaySize: display).rect(in: .zero) == nil)
      let wild = CGRect(x: CGFloat.nan, y: 1, width: 0, height: 1)
      #expect(TextCaret(rect: wild, displaySize: display).rect(in: video) == nil)
    }

    @Test func withoutACaretPanelsGoByTheLastClick() {
      #expect(
        TextCaret.fallback(in: video, near: CGPoint(x: 50, y: 100))
          == CGRect(x: 50, y: 91, width: 0, height: 18))
      // No click yet, or one outside the picture.
      let corner = CGRect(x: 26, y: 36, width: 0, height: 18)
      #expect(TextCaret.fallback(in: video, near: nil) == corner)
      #expect(TextCaret.fallback(in: video, near: CGPoint(x: 500, y: 500)) == corner)
    }
  }

  @Suite("Typing with the keyboard layout alone")
  @MainActor
  struct LayoutKeysTests {
    /// Swift Testing cannot call a mutating method inside `#expect`.
    private final class Typist {
      private var keys = LayoutKeys()
      let layout: LayoutKeys.Layout?

      init(_ layout: LayoutKeys.Layout?) { self.layout = layout }

      func type(_ key: Int, _ modifiers: NSEvent.ModifierFlags = []) -> LayoutKeys.Typed {
        keys.type(keyCode: UInt16(key), modifiers: modifiers, layout: layout)
      }
      func reset() { keys.reset() }
    }

    /// A layout that macOS ships. It need not be switched on.
    private func typist(_ name: String) throws -> Typist {
      let layout: LayoutKeys.Layout = try #require(
        LayoutKeys.Layout.named("com.apple.keylayout." + name))
      return Typist(layout)
    }

    @Test func lettersDigitsAndShift() throws {
      let us = try typist("US")
      #expect(us.type(kVK_ANSI_A) == .text("a"))
      #expect(us.type(kVK_ANSI_A, .shift) == .text("A"))
      #expect(us.type(kVK_ANSI_A, .capsLock) == .text("A"))
      #expect(us.type(kVK_ANSI_1, .shift) == .text("!"))
      #expect(us.type(kVK_Space) == .text(" "))
      #expect(us.type(kVK_ANSI_S, .option) == .text("ß"))
    }

    @Test func keysThatTypeNothing() throws {
      let us = try typist("US")
      for key in [
        kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape, kVK_Delete, kVK_ForwardDelete,
        kVK_LeftArrow, kVK_UpArrow, kVK_Home, kVK_PageDown, kVK_F5,
      ] {
        #expect(us.type(key) == .none, "key code \(key)")
      }
      // Without a layout nothing types, and the press stays a key.
      #expect(Typist(nil).type(kVK_ANSI_A) == .none)
    }

    @Test func deadKeysTypeWithTheNextPress() throws {
      let us = try typist("US")
      #expect(us.type(kVK_ANSI_E, .option) == .pending)
      #expect(us.type(kVK_ANSI_E) == .text("é"))
      #expect(us.type(kVK_ANSI_E) == .text("e"))
      // The accent alone, by pressing Space after it.
      #expect(us.type(kVK_ANSI_N, .option) == .pending)
      #expect(us.type(kVK_Space) == .text("˜"))
      // Forgetting the dead key leaves the plain letter.
      #expect(us.type(kVK_ANSI_U, .option) == .pending)
      us.reset()
      #expect(us.type(kVK_ANSI_U) == .text("u"))
    }

    @Test func deleteTakesBackADeadKeyAndNothingElse() throws {
      let us = try typist("US")
      #expect(us.type(kVK_ANSI_E, .option) == .pending)
      // Not a key for Android, which would delete the letter before the accent.
      #expect(us.type(kVK_Delete) == .pending)
      #expect(us.type(kVK_ANSI_E) == .text("e"))
      #expect(us.type(kVK_Delete) == .none)
    }

    /// A layout can put a whole phrase on one key. macOS ships none that does.
    @Test func aKeyCanTypeAPhrase() {
      let phrase = "correct horse battery"
      let custom = Typist(LayoutKeys.Layout(table: layoutTable(typing: phrase)))
      #expect(custom.type(kVK_ANSI_A) == .text(phrase))
      #expect(custom.type(kVK_ANSI_S) == .none)
    }

    /// The smallest `UCKeyboardLayout`: one table of two keys, the first of which types `text`.
    private func layoutTable(typing text: String) -> Data {
      var data = Data()
      func add(_ values: UInt16...) {
        for value in values { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
      }
      func add32(_ values: UInt32...) {
        for value in values { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
      }
      let units = Array(text.utf16)
      // The header, then one keyboard type that covers all of them.
      add(UInt16(kUCKeyLayoutHeaderFormat), 0)
      add32(0, 1)
      add32(0, .max, 40, 52, 0, 0, 68)
      // At 40: every combination of modifiers uses table 0.
      add(UInt16(kUCKeyModifiersToTableNumFormat), 0)
      add32(1)
      add(0, 0)
      // At 52: one table of two keys, at 64.
      add(UInt16(kUCKeyToCharTableIndexFormat), 2)
      add32(1, 64)
      // 0x8000 names the first sequence below, and 0xFFFE types nothing.
      add(0x8000, 0xFFFE)
      // At 68: one sequence, from its start to its end, counted from here.
      let start = UInt16(8)
      add(UInt16(kUCKeySequenceDataIndexFormat), 1, start, start + UInt16(units.count * 2))
      for unit in units { add(unit) }
      return data
    }

    /// A password with German, Cyrillic or Greek letters has to stay typeable.
    @Test func otherLayoutsTypeTheirOwnLetters() throws {
      let german = try typist("German")
      #expect(german.type(kVK_ANSI_Y) == .text("z"))
      #expect(german.type(kVK_ANSI_Semicolon) == .text("ö"))
      #expect(german.type(kVK_ANSI_Semicolon, .shift) == .text("Ö"))
      let russian = try typist("Russian")
      #expect(russian.type(kVK_ANSI_F) == .text("а"))
      #expect(russian.type(kVK_ANSI_F, .shift) == .text("А"))
      let greek = try typist("Greek")
      #expect(greek.type(kVK_ANSI_A) == .text("α"))
    }
  }

  @Suite("Secure event input for passwords")
  struct SecureInputTests {
    /// Counts the system calls a `SecureInput` would make.
    private final class System {
      var enabled = 0
      var disabled = 0
      var refuses = false
      /// How often macOS has it on for this process. It must end at 0.
      var count: Int { enabled - disabled }

      func make() -> SecureInput {
        SecureInput(
          enable: { [self] in
            if refuses { return false }
            enabled += 1
            return true
          }, disable: { [self] in disabled += 1 })
      }
    }

    private let typingAPassword = SecureInput.Facts(
      isPasswordEditor: true, isInputEnabled: true, isFirstResponder: true, isKeyWindow: true,
      isAppActive: true)

    @Test func everyFactIsNeeded() {
      #expect(typingAPassword.wantsSecureInput)
      #expect(!SecureInput.Facts().wantsSecureInput)
      var facts = typingAPassword
      facts.isPasswordEditor = false
      #expect(!facts.wantsSecureInput)
      facts = typingAPassword
      facts.isInputEnabled = false
      #expect(!facts.wantsSecureInput)
      facts = typingAPassword
      facts.isFirstResponder = false
      #expect(!facts.wantsSecureInput)
      facts = typingAPassword
      facts.isKeyWindow = false
      #expect(!facts.wantsSecureInput)
      facts = typingAPassword
      facts.isAppActive = false
      #expect(!facts.wantsSecureInput)
    }

    @Test func itIsTakenOnceHoweverOftenItIsAskedFor() {
      let system = System()
      let secure = system.make()
      for _ in 0..<5 { secure.update(typingAPassword) }
      #expect(system.count == 1)
      #expect(secure.isOn)
      for _ in 0..<5 { secure.update(SecureInput.Facts()) }
      #expect(system.count == 0)
      #expect(system.disabled == 1)
      #expect(!secure.isOn)
    }

    /// Whatever order the facts change in, macOS's count never passes 1 and ends at 0.
    @Test func everySequenceOfChangesStaysBalanced() {
      let system = System()
      let secure = system.make()
      var facts = SecureInput.Facts()
      var state: UInt64 = 0x9E37_79B9_7F4A_7C15
      for _ in 0..<5_000 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        switch (state >> 33) % 5 {
        case 0: facts.isPasswordEditor.toggle()
        case 1: facts.isInputEnabled.toggle()
        case 2: facts.isFirstResponder.toggle()
        case 3: facts.isKeyWindow.toggle()
        default: facts.isAppActive.toggle()
        }
        secure.update(facts)
        #expect(system.count == (facts.wantsSecureInput ? 1 : 0))
        #expect(secure.isOn == facts.wantsSecureInput)
      }
      secure.set(false)
      #expect(system.count == 0)
    }

    @Test func aViewThatGoesAwayGivesItBack() {
      let system = System()
      var secure: SecureInput? = system.make()
      secure?.update(typingAPassword)
      #expect(system.count == 1)
      secure = nil
      #expect(system.count == 0)
      // One that never had it gives nothing back.
      secure = system.make()
      secure = nil
      #expect(system.disabled == 1)
    }

    @Test func aRefusalIsNotGivenBack() {
      let system = System()
      system.refuses = true
      let secure = system.make()
      secure.update(typingAPassword)
      #expect(!secure.isOn)
      secure.update(SecureInput.Facts())
      #expect(system.disabled == 0)
      // It is asked for again the next time it is wanted.
      system.refuses = false
      secure.update(typingAPassword)
      #expect(system.count == 1)
    }
  }

  @Suite("The view as a text input client")
  @MainActor
  struct InputViewTextTests {
    private let engine: StandInEngine
    private let view: InputView
    private let channel = RecordingChannel()

    init() throws {
      engine = try StandInEngine()
      view = InputView(
        frame: NSRect(x: 0, y: 0, width: 100, height: 200), display: 3,
        control: try EngineControl(socketPath: engine.path))
      view.textInput = channel
      view.clickedContent = true
    }

    private func focusEditor(_ editor: TextInputEditor = notes) {
      view.textInputEditorChanged(
        display: editor.display, package: editor.package, inputType: editor.inputType,
        imeOptions: editor.imeOptions, action: editor.customAction, isPassword: editor.isPassword,
        restarted: false)
    }

    /// The guest answers everything it was asked.
    private func inputSettles() { view.textInputApplied(through: channel.sequence) }

    @Test func macOSSeesATextViewOnlyWhileAnAndroidEditorHasInput() {
      #expect(view.inputContext == nil)
      focusEditor()
      #expect(view.inputContext != nil)
      view.textInputEditorLost()
      #expect(view.inputContext == nil)
      focusEditor()
      view.textInput = nil
      #expect(view.inputContext == nil)
    }

    private final class Tree: InputAccessibility {
      var roots = [NSAccessibilityElement()]
      var truncated = false
      var focusedElement: NSAccessibilityElement? { nil }
      var pictures = 0
      var focusLosses = 0
      func hitTest(_ point: NSPoint) -> NSAccessibilityElement? { nil }
      func inputFocusLost() { focusLosses += 1 }
      func pictureChanged() { pictures += 1 }
    }

    @Test func warnsOnTheHostOnlyWhenNoRootCanReportTruncation() {
      let tree = Tree()
      view.guestAccessibility = tree
      let standard = view.accessibilityRoleDescription()
      tree.truncated = true
      #expect(view.accessibilityRoleDescription() == standard)
      tree.roots = []
      #expect(view.accessibilityRoleDescription()?.hasPrefix("incomplete") == true)
      tree.truncated = false
      #expect(view.accessibilityRoleDescription() == standard)
    }

    @Test func onlyANewPictureSizeMovesTheAccessibilityTree() {
      let tree = Tree()
      view.guestAccessibility = tree
      let size = CGSize(width: 1080, height: 1920)
      view.pictureSize = size
      view.sourceSize = size
      view.sourceSize = .zero
      view.pictureSize = size
      #expect(tree.pictures == 1)
      view.pictureSize = CGSize(width: 1920, height: 1080)
      #expect(tree.pictures == 2)
    }

    @Test func aMessageOverTheVideoStaysReadableBesideTheAndroidTree() {
      let tree = Tree()
      view.guestAccessibility = tree
      #expect(view.accessibilityChildren()?.count == 1)
      view.addSubview(NSTextField(labelWithString: "Click inside this window to type"))
      let children = view.accessibilityChildren() ?? []
      #expect(children.count == 2)
      #expect(children.first as? NSAccessibilityElement === tree.roots[0])
    }

    @Test func pressingAnAccessibilityFieldLiftsGameTouchesWithoutCancellingThePress() async throws {
      let tree = Tree()
      view.guestAccessibility = tree
      let releases = Recorder<Void>()
      view.onFocusLost = { [weak view] in
        releases.values.append(())
        view?.setGameContacts([])
      }
      view.setGameContacts([TouchContact(id: 2, x: 0.5, y: 0.25)])
      view.willPressAccessibilityField()
      view.willPressAccessibilityField()
      #expect(!view.clickedContent)
      #expect(tree.focusLosses == 0)
      try #require(releases.values.count == 1)
      view.typing.post(KeyGate.Key(code: 1, isDown: true))
      #expect(try await engine.lines(3) == ["touch 3 2:16384:8192", "touch 3", "key 1 1"])
    }

    @Test func accessibilityTypingNeedsTheCurrentResponderAndAValidEditor() {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      let tree = Tree()
      view.guestAccessibility = tree
      defer {
        withExtendedLifetime(tree) { view.removeFromSuperview() }
      }
      view.hasKeyboardFocus = { (true, true) }
      focusEditor()
      view.setAccessibilityTyping(display: 9, password: false)
      #expect(channel.questions.isEmpty)
      #expect(window.makeFirstResponder(view))
      #expect(!view.isFocusedForTyping)
      view.setAccessibilityTyping(display: 9, password: false)
      #expect(!view.isFocusedForTyping)
      inputSettles()
      #expect(view.isFocusedForTyping)
      let center = NotificationCenter.default
      center.post(name: NSWindow.didResignKeyNotification, object: window)
      center.post(name: NSWindow.didBecomeKeyNotification, object: window)
      #expect(!view.isFocusedForTyping)
      view.insertText("late", replacementRange: noRange)
      #expect(channel.calls.isEmpty)

      view.setAccessibilityTyping(display: 9, password: false)
      center.post(name: NSWindow.willBeginSheetNotification, object: window)
      inputSettles()
      #expect(!view.isFocusedForTyping)
      view.hasKeyboardFocus = { (true, false) }
      view.setAccessibilityTyping(display: 9, password: false)
      view.hasKeyboardFocus = { (true, true) }
      inputSettles()
      #expect(!view.isFocusedForTyping)

      // An earlier click cannot admit typing into a newly activated password
      // while the editor is stale, or if secure event input was refused.
      view.clickedContent = true
      view.secureInput = SecureInput(enable: { false }, disable: {})
      view.willPressAccessibilityField()
      #expect(!view.isFocusedForTyping)
      view.insertText("waiting", replacementRange: noRange)
      #expect(channel.calls.isEmpty)
      view.setAccessibilityTyping(display: 9, password: true)
      #expect(!view.isFocusedForTyping)
      focusEditor(bank)
      inputSettles()
      #expect(!view.isFocusedForTyping)
      view.secureInput = SecureInput(enable: { true }, disable: {})
      focusEditor(bank)
      view.setAccessibilityTyping(display: 9, password: true)
      inputSettles()
      #expect(view.isFocusedForTyping)
      view.textInputEditorLost()
      #expect(!view.isFocusedForTyping)
      view.setAccessibilityTyping(display: 9, password: nil)
      #expect(!view.isFocusedForTyping)

      // A fresh click works on its own even when the watch stops.
      view.clickedContent = true
      view.setAccessibilityTyping(display: 9, password: nil)
      #expect(view.isFocusedForTyping)
      view.displayDisconnected()
      #expect(!view.isFocusedForTyping)
    }

    @Test func textFromTheInputSystemGoesToAndroid() {
      focusEditor()
      view.setMarkedText(
        NSAttributedString(string: "ni"), selectedRange: NSRange(location: 2, length: 0),
        replacementRange: noRange)
      #expect(view.hasMarkedText())
      #expect(view.markedRange() == NSRange(location: 0, length: 2))
      #expect(view.selectedRange() == NSRange(location: 2, length: 0))
      view.insertText("你", replacementRange: noRange)
      view.insertText(NSAttributedString(string: "😀"), replacementRange: noRange)
      #expect(!view.hasMarkedText())
      #expect(channel.calls == [.compose("ni", 2..<2, 0), .commit("你", 0), .commit("😀", 0)])

      var actual = NSRange()
      let text = view.attributedSubstring(
        forProposedRange: NSRange(location: 0, length: 99), actualRange: &actual)
      #expect(text?.string == "你😀")
      #expect(actual == NSRange(location: 0, length: 3))
      #expect(view.validAttributesForMarkedText().isEmpty)
      #expect(view.characterIndex(for: .zero) == NSNotFound)

      view.setMarkedText(
        "x", selectedRange: NSRange(location: 1, length: 0), replacementRange: noRange)
      view.unmarkText()
      #expect(channel.calls.suffix(2) == [.compose("x", 1..<1, 0), .finish])
    }

    @Test func aPasswordFieldIsNoTextViewForMacOS() {
      let range = NSRange(location: 0, length: 99)
      focusEditor(bank)
      // No input method, no dictation and no emoji picker gets a client to work with.
      #expect(view.inputContext == nil)
      #expect(view.isTypingText)
      view.insertText("ü", replacementRange: noRange)
      view.setMarkedText(
        "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
      #expect(channel.calls.isEmpty)
      #expect(view.attributedSubstring(forProposedRange: range, actualRange: nil) == nil)

      // The next field is a text view again.
      focusEditor()
      #expect(view.inputContext != nil)
      view.insertText("a", replacementRange: noRange)
      #expect(view.attributedSubstring(forProposedRange: range, actualRange: nil)?.string == "a")
    }

    @Test func aPasswordIsTypedByTheKeyboardLayoutAlone() throws {
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      focusEditor(bank)
      // The key code decides, whatever characters the event claims.
      #expect(view.typeText(with: try press(kVK_ANSI_H, "x")))
      #expect(view.typeText(with: try press(kVK_ANSI_I, "x", .shift)))
      #expect(view.typeText(with: try press(kVK_ANSI_2, "x")))
      // Option-E is a dead key. It types with the press after it.
      #expect(view.typeText(with: try press(kVK_ANSI_E, "x", .option)))
      #expect(channel.calls == [.commit("h", 0), .commit("I", 0), .commit("2", 0)])
      #expect(view.typeText(with: try press(kVK_ANSI_E, "x")))
      #expect(channel.calls.last == .commit("é", 0))

      // Keys that type nothing stay keys. Shortcuts never get here.
      let navigation: NSEvent.ModifierFlags = [.function, .numericPad]
      #expect(!view.typeText(with: try press(kVK_LeftArrow, "\u{F702}", navigation)))
      #expect(!view.typeText(with: try press(kVK_Delete, "\u{7F}")))
      #expect(!view.typeText(with: try press(kVK_Tab, "\t")))
      #expect(!view.typeText(with: try press(kVK_ANSI_V, "\u{16}", .control)))
      #expect(channel.calls.count == 4)
      // Return does what the editor says, and with Shift it is the app's business.
      #expect(view.typeText(with: try press(kVK_Return, "\r")))
      #expect(channel.calls.last == .action(6))
      inputSettles()
      #expect(!view.typeText(with: try press(kVK_Return, "\r", .shift)))
    }

    @Test func aHeldGameModifierDoesNotChangeAPassword() throws {
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      let held: Set<UInt16> = [UInt16(kVK_Control), UInt16(kVK_Shift), UInt16(kVK_Option)]
      let key = try press(kVK_ANSI_C, "x", [.control, .shift, .option])
      let filtered = try #require(KeyMap.keyPress(key, excluding: held))
      focusEditor(bank)
      #expect(view.typeText(with: filtered))
      #expect(channel.calls == [.commit("c", 0)])
      #expect(!view.typeText(with: try press(kVK_ANSI_C, "x", .control)))
    }

    @Test(.enabled("needs a plain keyboard layout", usesKeyboardLayout))
    func aHeldGameModifierDoesNotChangeTheTextEvent() throws {
      let event = try press(kVK_ANSI_C, "C", [.shift, .control])
      let plain = try #require(event.characters(byApplyingModifiers: []))
      let held: Set<UInt16> = [UInt16(kVK_Control), UInt16(kVK_Shift)]
      let text = try #require(KeyMap.keyPress(event, excluding: held))
      #expect(text.characters == plain)
      #expect(text.charactersIgnoringModifiers == plain)
      #expect(text.modifierFlags.isDisjoint(with: [.control, .shift]))
      #expect(text.keyCode == event.keyCode)
      #expect(KeyMap.keyPress(event, excluding: []) === event)
      let command = try press(kVK_ANSI_C, "c", [.command, .control])
      #expect(KeyMap.keyPress(command, excluding: held) === command)
    }

    @Test func aLayoutChangeKeepsHeldKeysUntilTheDisplayIsReplaced() throws {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      defer { view.removeFromSuperview() }
      #expect(window.makeFirstResponder(view))
      view.clickedContent = true
      view.sourceSize = view.frame.size
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      view.keyDown(with: try press(kVK_ANSI_W, "W", .shift))
      let held = [KeyGate.Key(code: 42, isDown: true), .init(code: 17, isDown: true)]
      #expect(keys.values == held)
      view.sourceSize = .zero
      #expect(keys.values == held)
      view.sourceSize = CGSize(width: 200, height: 100)
      #expect(keys.values == held)
      #expect(view.isFocusedForTyping)
      view.displayDisconnected()
      #expect(keys.values == held + [.init(code: 17, isDown: false), .init(code: 42, isDown: false)])
      #expect(!view.isFocusedForTyping)
    }

    @Test func gameModifiersDoNotReachAndroidOnTheNextClickOrKey() throws {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      defer { view.removeFromSuperview() }
      #expect(window.makeFirstResponder(view))
      view.sourceSize = view.frame.size
      view.gameKeys = { [UInt16(kVK_Control), UInt16(kVK_Shift), UInt16(kVK_Option)] }
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      let click = try #require(
        NSEvent.mouseEvent(
          with: .leftMouseDown, location: NSPoint(x: 50, y: 100),
          modifierFlags: [.control, .shift],
          timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
      view.mouseDown(with: click)
      #expect(view.isFocusedForTyping)
      #expect(keys.values.isEmpty)
      view.keyDown(with: try press(kVK_ANSI_C, "C", [.control, .shift]))
      view.keyDown(with: try press(kVK_Delete, "\u{7F}", .option))
      #expect(keys.values == [.init(code: 46, isDown: true), .init(code: 14, isDown: true)])
      view.releaseInput()
    }

    @Test func aDeadKeyDoesNotOutliveThePasswordField() throws {
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      focusEditor(bank)
      #expect(view.typeText(with: try press(kVK_ANSI_E, "x", .option)))
      focusEditor(bank)
      #expect(view.typeText(with: try press(kVK_ANSI_E, "x")))
      #expect(channel.calls == [.commit("e", 0)])
      #expect(view.typeText(with: try press(kVK_ANSI_E, "x", .option)))
      view.releaseInput()
      #expect(view.typeText(with: try press(kVK_ANSI_A, "x")))
      #expect(channel.calls.last == .commit("a", 0))
    }

    /// Puts the view where a password can be typed, with a stand-in for macOS's calls.
    private func watchSecureInput() -> Recorder<Bool> {
      let calls = Recorder<Bool>()
      view.secureInput = SecureInput(
        enable: {
          calls.values.append(true)
          return true
        }, disable: { calls.values.append(false) })
      view.hasKeyboardFocus = { (isKeyWindow: true, isAppActive: true) }
      #expect(view.becomeFirstResponder())
      return calls
    }

    /// How often macOS has secure event input on for the view.
    private func held(_ calls: Recorder<Bool>) -> Int {
      calls.values.reduce(0) { $0 + ($1 ? 1 : -1) }
    }

    @Test func secureInputIsOnOnlyWhileAPasswordFieldHasInput() {
      let calls = watchSecureInput()
      #expect(calls.values.isEmpty)
      focusEditor()
      #expect(calls.values.isEmpty)
      focusEditor(bank)
      #expect(calls.values == [true])
      // The same field starting over, and its caret moving, change nothing.
      view.textInputEditorChanged(
        display: bank.display, package: bank.package, inputType: bank.inputType,
        imeOptions: bank.imeOptions, action: nil, isPassword: true, restarted: true)
      view.textInputCaretMoved(to: nil, displaySize: .zero)
      #expect(calls.values == [true])
      focusEditor()
      #expect(calls.values == [true, false])
      focusEditor(bank)
      view.textInputEditorLost()
      #expect(held(calls) == 0)
      #expect(calls.values.count == 4)
    }

    @Test func everyWayOutOfAPasswordFieldGivesSecureInputBack() {
      let calls = watchSecureInput()
      let exits: [(String, @MainActor (InputView) -> Void)] = [
        ("another editor", {
          $0.textInputEditorChanged(
              display: notes.display, package: notes.package, inputType: notes.inputType,
              imeOptions: notes.imeOptions, action: nil, isPassword: false, restarted: false)
        }),
        ("no editor", { $0.textInputEditorLost() }),
        ("the session ends", { $0.textInput = nil }),
        ("a pause", { $0.isInputEnabled = false }),
        ("losing first responder", { _ = $0.resignFirstResponder() }),
        ("released input", { $0.hasKeyboardFocus = { (false, true) }; $0.releaseInput() }),
        ("leaving the window", { $0.viewWillMove(toWindow: nil) }),
      ]
      for (name, leave) in exits {
        view.textInput = channel
        view.isInputEnabled = true
        view.hasKeyboardFocus = { (isKeyWindow: true, isAppActive: true) }
        #expect(view.becomeFirstResponder())
        focusEditor(bank)
        #expect(held(calls) == 1, "before \(name)")
        leave(view)
        #expect(held(calls) == 0, "after \(name)")
      }
    }

    @Test func secureInputFollowsTheWindowAndTheApp() {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 200), styleMask: [.borderless],
        backing: .buffered, defer: true)
      window.contentView?.addSubview(view)
      let calls = watchSecureInput()
      focusEditor(bank)
      #expect(held(calls) == 1)

      let center = NotificationCenter.default
      view.hasKeyboardFocus = { (isKeyWindow: true, isAppActive: false) }
      center.post(name: NSApplication.didResignActiveNotification, object: nil)
      #expect(held(calls) == 0)
      view.hasKeyboardFocus = { (isKeyWindow: true, isAppActive: true) }
      center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
      #expect(held(calls) == 1)

      view.hasKeyboardFocus = { (isKeyWindow: false, isAppActive: true) }
      center.post(name: NSWindow.didResignKeyNotification, object: window)
      #expect(held(calls) == 0)
      // The field still has input, so a window that is key again turns it back on.
      view.hasKeyboardFocus = { (isKeyWindow: true, isAppActive: true) }
      center.post(name: NSWindow.didBecomeKeyNotification, object: window)
      #expect(held(calls) == 1)

      view.removeFromSuperview()
      #expect(held(calls) == 0)
      center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
      #expect(held(calls) == 0)
    }

    /// Nothing may come later to correct a window or an app that has yet to catch up with its
    /// own notification.
    @Test func losingTheKeyboardGivesSecureInputBackWhateverTheWindowSays() {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 200), styleMask: [.borderless],
        backing: .buffered, defer: true)
      window.contentView?.addSubview(view)
      let calls = watchSecureInput()
      let center = NotificationCenter.default
      focusEditor(bank)
      #expect(held(calls) == 1)
      center.post(name: NSWindow.didResignKeyNotification, object: window)
      #expect(held(calls) == 0)
      center.post(name: NSWindow.didBecomeKeyNotification, object: window)
      #expect(held(calls) == 1)
      center.post(name: NSApplication.didResignActiveNotification, object: nil)
      #expect(held(calls) == 0)
      center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
      #expect(held(calls) == 1)
      view.removeFromSuperview()
      #expect(held(calls) == 0)
    }

    @Test func theLockScreenIsAPasswordThoughItHasNoEditor() throws {
      let calls = watchSecureInput()
      view.textInputEditorLost()
      view.textInputTakesRawPassword(true)
      #expect(held(calls) == 1)
      #expect(view.isTypingText)
      // Raw keys type it, and macOS sees no text view.
      #expect(view.inputContext == nil)
      #expect(!view.typeText(with: try press(kVK_ANSI_H, "h")))
      #expect(channel.calls.isEmpty)
      view.textInputTakesRawPassword(true)
      #expect(calls.values.count == 1)

      // Unlocking, an editor and the end of the session each end it.
      view.textInputTakesRawPassword(false)
      #expect(held(calls) == 0)
      #expect(!view.isTypingText)
      view.textInputTakesRawPassword(true)
      focusEditor()
      #expect(held(calls) == 0)
      view.textInputEditorLost()
      #expect(held(calls) == 0)
      view.textInputTakesRawPassword(true)
      view.textInput = nil
      #expect(held(calls) == 0)
    }

    @Test func aWindowThatIsNotKeyNeverTurnsSecureInputOn() {
      // Nothing stands in for the window here. The view has none.
      let calls = Recorder<Bool>()
      view.secureInput = SecureInput(
        enable: {
          calls.values.append(true)
          return true
        }, disable: { calls.values.append(false) })
      #expect(view.becomeFirstResponder())
      focusEditor(bank)
      #expect(calls.values.isEmpty)
    }

    @Test func keysBelongToTypingWhileAnEditorHasInput() {
      #expect(!view.isTypingText)
      focusEditor()
      #expect(view.isTypingText)
      view.setMarkedText(
        "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
      #expect(view.isTypingText)
      view.textInputEditorLost()
      #expect(!view.isTypingText)
      focusEditor(bank)
      #expect(view.isTypingText)
      view.textInput = nil
      #expect(!view.isTypingText)
    }

    /// Game controls tell a composition from plain typing by this.
    @Test func theViewSaysWhetherACompositionIsOpen() {
      focusEditor()
      #expect(!view.isComposingText)
      view.setMarkedText(
        "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
      #expect(view.isComposingText && view.isTypingText)
      view.insertText("你", replacementRange: noRange)
      #expect(!view.isComposingText && view.isTypingText)
      // A composition never outlives its editor, so the keyboard goes back to the game whole.
      view.setMarkedText(
        "hao", selectedRange: NSRange(location: 3, length: 0), replacementRange: noRange)
      view.textInputEditorLost()
      #expect(!view.isComposingText && !view.isTypingText && !view.hasMarkedText())
      // A password is typed by the layout alone, so nothing is ever composed there.
      focusEditor(bank)
      #expect(!view.isComposingText && view.isTypingText)
    }

    @Test func commandsWithoutAKeyPressReachAndroidThroughTheSession() {
      focusEditor(search)
      view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
      view.doCommand(by: #selector(NSResponder.moveLeft(_:)))
      #expect(channel.calls == [.action(3), .key(21, 0)])
    }

    @Test func nothingIsTypedIntoAPausedGuest() {
      focusEditor()
      view.setMarkedText(
        "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
      view.isInputEnabled = false
      // The open text is closed on the way into the pause.
      #expect(channel.calls == [.compose("ni", 2..<2, 0), .finish])
      view.insertText("😀", replacementRange: noRange)
      view.setMarkedText(
        "n", selectedRange: NSRange(location: 1, length: 0), replacementRange: noRange)
      view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
      #expect(channel.calls.count == 2)
      view.isInputEnabled = true
      view.clickedContent = true
      view.insertText("😀", replacementRange: noRange)
      #expect(channel.calls.last == .commit("😀", 0))
    }

    /// The emoji picker and dictation need no key press, so the rule has to hold here too.
    @Test func textNeedsAClickAfterTheWindowBecomesKey() throws {
      func window(for view: InputView) -> NSWindow {
        let window = NSWindow(
          contentRect: NSRect(x: 0, y: 0, width: 100, height: 200), styleMask: [.borderless],
          backing: .buffered, defer: true)
        window.contentView?.addSubview(view)
        return window
      }
      func pick() -> Bool {
        let count = channel.calls.count
        view.insertText("😀", replacementRange: noRange)
        return channel.calls.count > count
      }
      let own = window(for: view)
      let center = NotificationCenter.default
      focusEditor()
      #expect(!pick())
      view.clickedContent = true
      #expect(pick())

      // The emoji picker may take key status and give it back. What it picks still arrives.
      center.post(name: NSWindow.didResignKeyNotification, object: own)
      #expect(pick())
      center.post(name: NSWindow.didBecomeKeyNotification, object: own)
      #expect(pick())

      // After another app it takes a click.
      center.post(name: NSApplication.didResignActiveNotification, object: nil)
      center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
      #expect(!pick())

      // And after another Android window.
      view.clickedContent = true
      center.post(name: NSWindow.didResignKeyNotification, object: own)
      let otherEngine = try StandInEngine()
      let other = InputView(
        frame: view.frame, display: 4, control: try EngineControl(socketPath: otherEngine.path))
      let second = window(for: other)
      center.post(name: NSWindow.didBecomeKeyNotification, object: second)
      center.post(name: NSWindow.didBecomeKeyNotification, object: own)
      #expect(!pick())
      view.removeFromSuperview()
      other.removeFromSuperview()
    }

    @Test func panelsOpenAtTheAndroidCaret() {
      let window = NSWindow(
        contentRect: NSRect(x: 300, y: 400, width: 100, height: 200), styleMask: [.borderless],
        backing: .buffered, defer: true)
      window.contentView?.addSubview(view)
      view.sourceSize = CGSize(width: 1_000, height: 2_000)
      focusEditor()

      // No caret yet: near the bottom left of the picture.
      var actual = NSRange()
      let range = NSRange(location: 0, length: 0)
      #expect(
        view.firstRect(forCharacterRange: range, actualRange: &actual)
          == NSRect(x: 316, y: 416, width: 0, height: 18))
      #expect(actual == range)

      view.textInputCaretMoved(
        to: CGRect(x: 500, y: 1_000, width: 0, height: 40),
        displaySize: CGSize(width: 1_000, height: 2_000))
      #expect(
        view.firstRect(forCharacterRange: range, actualRange: nil)
          == NSRect(x: 350, y: 496, width: 0, height: 4))

      // The display's size travels with the caret, so a caret from before a resize still fits.
      view.textInputCaretMoved(
        to: CGRect(x: 250, y: 500, width: 0, height: 20),
        displaySize: CGSize(width: 500, height: 1_000))
      #expect(
        view.firstRect(forCharacterRange: range, actualRange: nil)
          == NSRect(x: 350, y: 496, width: 0, height: 4))

      view.textInputCaretMoved(to: nil, displaySize: .zero)
      #expect(view.firstRect(forCharacterRange: range, actualRange: nil).minX == 316)
      view.removeFromSuperview()
      #expect(view.firstRect(forCharacterRange: range, actualRange: nil) == .zero)
    }

    @Test func keysReachTheEngineAfterTheTextBeforeThem() async throws {
      focusEditor()
      view.insertText("요", replacementRange: noRange)
      view.typing.post(KeyGate.Key(code: 28, isDown: true))
      view.typing.post(KeyGate.Key(code: 28, isDown: false))
      // A key that goes out at once would arrive before this one.
      view.textInputApplied(through: 1)
      view.typing.post(KeyGate.Key(code: 1, isDown: true))
      #expect(try await engine.lines(3) == ["key 28 1", "key 28 0", "key 1 1"])
    }

    @Test func aClickReachesTheEngineAfterTheTextBeforeIt() async throws {
      view.sourceSize = CGSize(width: 100, height: 200)
      focusEditor()
      view.insertText("a", replacementRange: noRange)
      view.typing.post(.down(TouchContact(id: 1, x: 0.5, y: 0.5)))
      view.typing.post(.up)
      // A key after the click goes after it.
      view.typing.post(KeyGate.Key(code: 1, isDown: true))
      view.textInputApplied(through: 1)
      let lines = try await engine.lines(3)
      #expect(lines[0].hasPrefix("touch 3 1:"))
      #expect(lines[1] == "touch 3")
      #expect(lines[2] == "key 1 1")
    }

    @Test func aQueuedDragKeepsItsPositionDuringLiveResize() async throws {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      defer { view.removeFromSuperview() }
      #expect(window.makeFirstResponder(view))
      view.clickedContent = true
      view.onGamepadReport = { _ in true }
      view.sourceSize = view.frame.size
      focusEditor()
      view.insertText("a", replacementRange: noRange)
      try #require(channel.calls == [.commit("a", 0)])

      func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
        try #require(
          NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
      }
      view.mouseDown(with: try mouse(.leftMouseDown, x: 25, y: 150))
      view.mouseDragged(with: try mouse(.leftMouseDragged, x: 50, y: 100))
      view.mouseUp(with: try mouse(.leftMouseUp, x: 75, y: 50))
      // AppKit scales the same Android picture while the user drags the window edge.
      view.setFrameSize(NSSize(width: 300, height: 200))
      inputSettles()
      // The first click also resets the controller to neutral.
      let lines = try await engine.lines(5).filter { $0.hasPrefix("touch ") }
      #expect(lines == [
        "touch 3 1:8192:8192", "touch 3 1:16384:16384", "touch 3 1:24575:24575", "touch 3",
      ])
    }

    @Test func cancellingThePointerKeepsGameTouchesUntilTheirRelease() async throws {
      view.sourceSize = view.frame.size
      view.typing.post(.down(TouchContact(id: 1, x: 0.5, y: 0.5)))
      view.setGameContacts([TouchContact(id: 2, x: 0.25, y: 0.5)])
      view.cancelPointerInput()
      view.cancelPointerInput()
      view.setGameContacts([])
      #expect(try await engine.lines(4) == [
        "touch 3 1:16384:16384", "touch 3 2:8192:16384 1:16384:16384",
        "touch 3 2:8192:16384", "touch 3",
      ])
    }

    @Test(arguments: [false, true])
    func aQueuedClickCannotLandAfterFocusOrLayoutChanges(lostFocus: Bool) async throws {
      view.sourceSize = CGSize(width: 100, height: 200)
      focusEditor()
      view.insertText("a", replacementRange: noRange)
      view.typing.post(.down(TouchContact(id: 1, x: 0.5, y: 0.5)))
      view.typing.post(.up)
      if lostFocus {
        view.cancelPointerInput()
      } else {
        // The window was covered and now has a new layout.
        view.sourceSize = .zero
        view.sourceSize = CGSize(width: 200, height: 100)
      }
      view.typing.post(KeyGate.Key(code: 1, isDown: true))
      view.textInputApplied(through: 1)
      let lines = try await engine.lines(1)
      #expect(lines == ["key 1 1"])
    }

    /// A key press as AppKit delivers it. The characters are given, so the Mac's current
    /// keyboard layout does not matter.
    private func press(
      _ keyCode: Int, _ characters: String, _ flags: NSEvent.ModifierFlags = [],
      isRepeat: Bool = false, type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
      try #require(
        NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
          context: nil, characters: characters, charactersIgnoringModifiers: characters,
          isARepeat: isRepeat, keyCode: UInt16(keyCode)))
    }

    private func keyboardWindow() throws -> (KeyWindow, Recorder<KeyGate.Key>) {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView = view
      try #require(window.makeFirstResponder(view))
      view.clickedContent = true
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      return (window, keys)
    }

    @Test(arguments: [
      (kVK_LeftArrow, kVK_Home, 105), (kVK_RightArrow, kVK_End, 106),
      (kVK_UpArrow, kVK_PageUp, 103), (kVK_DownArrow, kVK_PageDown, 108),
      (kVK_Delete, kVK_ForwardDelete, 14),
    ])
    func pressingFnCanChangeTheCodeOfAKeyUp(key: Int, remap: Int, code: Int) throws {
      let (window, keys) = try keyboardWindow()
      defer { window.contentView = nil }
      view.keyDown(with: try press(key, ""))
      view.flagsChanged(with: try press(kVK_Function, "", .function, type: .flagsChanged))
      view.keyDown(with: try press(remap, "", .function, isRepeat: true))
      view.keyUp(with: try press(remap, "", .function, type: .keyUp))
      view.flagsChanged(with: try press(kVK_Function, "", type: .flagsChanged))
      #expect(keys.values == [
        .init(code: UInt16(code), isDown: true), .init(code: UInt16(code), isDown: false),
      ])
    }

    @Test(arguments: [false, true])
    func aCommandEquivalentCanBeTheFirstSignOfCommand(system: Bool) throws {
      let (window, keys) = try keyboardWindow()
      defer { window.contentView = nil }
      view.keyDown(with: try press(kVK_Delete, "\u{7F}", .shift))
      // No Command flagsChanged or Delete up reached the view.
      let event = try system
        ? press(kVK_ANSI_F, "f", [.command, .control])
        : press(kVK_Delete, "\u{7F}", .command, isRepeat: true)
      _ = view.performKeyEquivalent(with: event)
      view.flagsChanged(with: try press(kVK_Command, "", type: .flagsChanged))
      #expect(keys.values == [
        .init(code: 42, isDown: true), .init(code: 14, isDown: true),
        .init(code: 14, isDown: false), .init(code: 42, isDown: false),
      ])
    }

    @Test(arguments: [true, false])
    func aShortcutEndsOwnershipOfATextRepeat(menu: Bool) throws {
      let (window, keys) = try keyboardWindow()
      defer { window.contentView = nil }
      // The text system took A. AppKit can swallow its release during a shortcut.
      view.typing.textKeys.insert(UInt16(kVK_ANSI_A))
      if menu {
        NotificationCenter.default.post(
          name: NSMenu.didBeginTrackingNotification, object: NSMenu(title: "Edit"))
      } else {
        view.flagsChanged(with: try press(kVK_Command, "", .command, type: .flagsChanged))
        view.flagsChanged(with: try press(kVK_Command, "", type: .flagsChanged))
      }
      view.keyDown(with: try press(kVK_ANSI_A, "A", .shift, isRepeat: true))
      #expect(view.typing.textKeys.isEmpty)
      #expect(keys.values.isEmpty)
    }

    @Test func aDelayedShortcutKeepsTheGamesShiftOutOfAndroid() throws {
      let (window, keys) = try keyboardWindow()
      defer { window.contentView = nil }
      view.gameKeys = { [UInt16(kVK_Shift)] }
      focusEditor()
      let tab = try press(kVK_Tab, "\t")
      #expect(view.sendKey(with: tab))
      view.keyUp(with: try press(kVK_Tab, "\t", type: .keyUp))
      // Keep later events behind a press waiting for Tab's new editor.
      try #require(view.typing.hold(waits: true) {})
      let flags: NSEvent.ModifierFlags = [.shift, .command]
      view.flagsChanged(with: try press(kVK_Command, "", flags, type: .flagsChanged))
      let shortcut = try press(kVK_LeftArrow, "\u{F702}", flags)
      #expect(view.performKeyEquivalent(with: shortcut))
      view.flagsChanged(with: try press(kVK_Command, "", .shift, type: .flagsChanged))
      view.gameKeys = { [] }
      view.flagsChanged(with: try press(kVK_Shift, "", type: .flagsChanged))
      #expect(keys.values.count == 2)
      inputSettles()
      #expect(keys.values == [
        .init(code: 15, isDown: true), .init(code: 15, isDown: false),
        .init(code: 102, isDown: true), .init(code: 102, isDown: false),
      ])
    }

    @Test(arguments: [false, true])
    func aRepeatFromAnotherWindowCannotStartAPress(inEditor: Bool) throws {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      defer { view.removeFromSuperview() }
      #expect(window.makeFirstResponder(view))
      view.clickedContent = true
      if inEditor { focusEditor() }
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      let held = try press(kVK_ANSI_W, "w", isRepeat: true)
      view.keyDown(with: try press(kVK_ANSI_W, "W", .shift, isRepeat: true))
      view.keyDown(with: held)
      view.keyUp(with: try press(kVK_ANSI_W, "w"))
      #expect(keys.values.isEmpty)
      #expect(channel.calls.isEmpty)
      if inEditor { view.textInputEditorLost() }
      view.keyDown(with: try press(kVK_ANSI_W, "w"))
      view.keyDown(with: held)
      view.keyUp(with: try press(kVK_ANSI_W, "w"))
      #expect(keys.values == [.init(code: 17, isDown: true), .init(code: 17, isDown: false)])
    }

    @Test func optionDeleteOnlyRepeatsWhereItStarted() throws {
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      let down = try press(kVK_Delete, "\u{7F}", .option)
      let held = try press(kVK_Delete, "\u{7F}", .option, isRepeat: true)
      let tap: [KeyGate.Key] = [
        .init(code: 29, isDown: true), .init(code: 14, isDown: true),
        .init(code: 14, isDown: false), .init(code: 29, isDown: false),
      ]
      #expect(view.sendKey(with: down))
      #expect(view.sendKey(with: held))
      view.keyUp(with: down)
      #expect(view.sendKey(with: held))
      #expect(keys.values == tap + tap)
      #expect(view.sendKey(with: down))
      view.releaseInput()
      view.clickedContent = true
      #expect(view.sendKey(with: held))
      #expect(keys.values == tap + tap + tap)
    }

    @Test func anArrowCanSwitchBetweenHeldAndWordMovement() throws {
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      let left = try press(kVK_LeftArrow, "\u{F702}")
      let word = try press(kVK_LeftArrow, "\u{F702}", .option, isRepeat: true)
      let held = try press(kVK_LeftArrow, "\u{F702}", isRepeat: true)
      #expect(view.sendKey(with: left))
      #expect(view.sendKey(with: word))
      #expect(view.sendKey(with: held))
      #expect(view.sendKey(with: held))
      view.keyUp(with: left)
      let move = [KeyGate.Key(code: 105, isDown: true), .init(code: 105, isDown: false)]
      let byWord = [KeyGate.Key(code: 29, isDown: true)] + move + [.init(code: 29, isDown: false)]
      #expect(keys.values == move + byWord + move)
    }

    @Test func commandDeleteCannotRepeatAcrossFocusOrCommandRelease() throws {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      defer { view.removeFromSuperview() }
      #expect(window.makeFirstResponder(view))
      view.clickedContent = true
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      let down = try press(kVK_Delete, "\u{7F}", .command)
      let held = try press(kVK_Delete, "\u{7F}", .command, isRepeat: true)
      let line: [KeyGate.Key] = [
        .init(code: 56, isDown: true), .init(code: 14, isDown: true),
        .init(code: 14, isDown: false), .init(code: 56, isDown: false),
      ]
      #expect(view.performKeyEquivalent(with: held))
      #expect(keys.values.isEmpty)
      #expect(view.performKeyEquivalent(with: down))
      #expect(view.performKeyEquivalent(with: held))
      view.flagsChanged(with: try press(kVK_Command, ""))
      #expect(view.performKeyEquivalent(with: held))
      #expect(keys.values == line + line)
      #expect(view.performKeyEquivalent(with: down))
      view.releaseInput()
      window.isKey = false
      #expect(window.firstResponder === view)
      #expect(!view.performKeyEquivalent(with: down))
      window.isKey = true
      view.clickedContent = true
      #expect(view.performKeyEquivalent(with: held))
      #expect(keys.values == line + line + line)
    }

    @Test func keyUpCanEndAShortcutWithoutStartingAnotherModifier() throws {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      defer { view.removeFromSuperview() }
      #expect(window.makeFirstResponder(view))
      view.clickedContent = true
      let keys = Recorder<KeyGate.Key>()
      view.typing.postKey = { keys.values.append($0) }
      let down = try press(kVK_LeftArrow, "\u{F702}", [.command, .shift])
      let held = try press(kVK_LeftArrow, "\u{F702}", [.command, .shift], isRepeat: true)
      #expect(view.performKeyEquivalent(with: down))
      // No flagsChanged. The next key up shows that Command and Shift are both up.
      let up = try #require(
        NSEvent.keyEvent(
          with: .keyUp, location: .zero, modifierFlags: .control, timestamp: 0, windowNumber: 0,
          context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false,
          keyCode: UInt16(kVK_ANSI_W)))
      view.keyUp(with: up)
      #expect(view.performKeyEquivalent(with: held))
      #expect(keys.values == [
        .init(code: 42, isDown: true), .init(code: 102, isDown: true),
        .init(code: 102, isDown: false), .init(code: 42, isDown: false),
      ])
    }

    @Test func aLetterEndsTheRepeatOfAHeldKey() async throws {
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      focusEditor(bank)
      // A finger that the game controls hold down is not a key, so it stays.
      view.setGameContacts([TouchContact(id: 2, x: 0.5, y: 0.25)])
      #expect(view.sendKey(with: try press(kVK_Delete, "\u{7F}")))
      #expect(view.typeText(with: try press(kVK_ANSI_H, "x")))
      #expect(channel.calls == [.commit("h", 0)])
      // The letter names the release, so Android sees it first.
      #expect(channel.keysBefore == [1: [14, -14]])
      // The key's own release has nothing left to do.
      view.keyUp(with: try press(kVK_Delete, "\u{7F}"))
      view.typing.applied(through: channel.sequence)
      #expect(view.sendKey(with: try press(kVK_Escape, "\u{1B}")))
      #expect(
        try await engine.lines(4)
          == ["touch 3 2:16384:8192", "key 14 1", "key 14 0", "key 1 1"])
    }

    /// The characters of these events are not what the layout types, so a letter that went
    /// through the text system would show.
    @Test func lettersAfterTabWaitUntilThePasswordFieldIsKnown() throws {
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      focusEditor()
      #expect(view.sendKey(with: try press(kVK_Tab, "\t")))
      #expect(view.typeText(with: try press(kVK_ANSI_H, "x")))
      #expect(view.typeText(with: try press(kVK_ANSI_I, "x", .shift)))
      #expect(channel.calls.isEmpty)
      focusEditor(bank)
      #expect(channel.calls.isEmpty)
      inputSettles()
      #expect(channel.calls == [.commit("h", 0), .commit("I", 0)])
      #expect(!view.hasMarkedText())
    }

    @Test(arguments: [kVK_Return, kVK_ANSI_KeypadEnter])
    func queuedReturnRepeatUsesTheNextEditorsAction(key: Int) throws {
      var first = bank
      first.imeOptions = 5  // Next
      focusEditor()
      #expect(view.sendKey(with: try press(kVK_Tab, "\t")))
      let characters = key == kVK_Return ? "\r" : "\u{3}"
      let down = try press(key, characters)
      #expect(view.typeText(with: down))
      #expect(view.typeText(with: try press(key, characters, isRepeat: true)))
      view.keyUp(with: down)
      #expect(channel.calls.isEmpty)
      focusEditor(first)
      inputSettles()
      #expect(channel.calls == [.action(5)])
      #expect(view.typing.textKeys.contains(UInt16(key)))
      focusEditor(bank)
      inputSettles()
      #expect(channel.calls == [.action(5), .action(6)])
      #expect(view.typing.textKeys.isEmpty)
    }

    /// The first Return becomes a raw key. Typing H will release it, which
    /// can move input again before the Mac knows where H belongs.
    private func queueLetterAfterRawReturn(_ key: Int) throws -> NSEvent {
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      var raw = bank
      raw.imeOptions = 1  // No editor action
      focusEditor(raw)
      #expect(view.sendKey(with: try press(kVK_Tab, "\t")))
      let down = try press(key, key == kVK_Return ? "\r" : "\u{3}")
      let letter = try press(kVK_ANSI_H, "x")
      #expect(view.typeText(with: down))
      #expect(view.typeText(with: letter))
      view.keyUp(with: down)
      view.keyUp(with: letter)
      inputSettles()
      #expect(channel.calls.isEmpty)
      #expect(view.typing.isUnsure)
      return down
    }

    @Test(arguments: [kVK_Return, kVK_ANSI_KeypadEnter])
    func aSecondReturnCanRepeatBehindTheFirstRelease(key: Int) throws {
      let down = try queueLetterAfterRawReturn(key)
      #expect(view.typeText(with: down))
      let characters = try #require(down.characters)
      #expect(view.typeText(with: try press(key, characters, isRepeat: true)))
      view.keyUp(with: down)
      var next = bank
      next.imeOptions = 5
      focusEditor(next)
      inputSettles()  // Return down
      inputSettles()  // Return up
      #expect(channel.calls == [.commit("h", 0), .action(5)])
      focusEditor(bank)
      inputSettles()
      #expect(channel.calls == [.commit("h", 0), .action(5), .action(6)])
      #expect(view.typing.textKeys.isEmpty)
    }

    @Test(arguments: [kVK_Return, kVK_ANSI_KeypadEnter])
    func releasingReturnDuringReplayKeepsTheLetterOutOfTheInputMethod(key: Int) throws {
      _ = try queueLetterAfterRawReturn(key)
      focusEditor()
      let before = channel.questions.count
      inputSettles()
      #expect(channel.questions.count == before + 1)
      #expect(channel.calls.isEmpty)
      focusEditor(bank)
      inputSettles()
      #expect(channel.calls == [.commit("h", 0)])
      #expect(view.typing.textKeys.isEmpty)
    }

    @Test(arguments: [kVK_Return, kVK_ANSI_KeypadEnter], [false, true])
    func shiftFollowsTheWaitingLetterOnce(key: Int, click: Bool) throws {
      let window = KeyWindow(
        contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      defer { view.removeFromSuperview() }
      view.clickedContent = true
      view.sourceSize = view.frame.size
      _ = watchSecureInput()
      let shifts = Recorder<Bool>()
      view.typing.postKey = { key in
        if key.code == 42 { shifts.values.append(key.isDown) }
      }
      _ = try queueLetterAfterRawReturn(key)
      inputSettles()  // Return down. H still waits for Return up.
      #expect(channel.calls.isEmpty)
      if click {
        let down = try #require(
          NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 50, y: 100), modifierFlags: .shift,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        view.mouseDown(with: down)
        view.mouseUp(with: down)
      } else {
        let letter = try press(kVK_ANSI_I, "x", .shift)
        view.keyDown(with: letter)
        view.keyUp(with: letter)
      }
      inputSettles()
      inputSettles()
      #expect(shifts.values == [true])
      view.releaseInput()
      #expect(channel.calls == (click ? [.commit("h", 0)] : [.commit("h", 0), .commit("I", 0)]))
      #expect(shifts.values == [true, false])
    }

    @Test func aGuestThatDoesNotSayGetsTheLayoutsLettersUnderSecureInput() throws {
      let clock = ManualClock()
      view.typing.delay = clock.delay
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      let calls = watchSecureInput()
      focusEditor()
      #expect(view.sendKey(with: try press(kVK_Tab, "\t")))
      #expect(view.typeText(with: try press(kVK_ANSI_H, "x")))
      #expect(held(calls) == 0)
      clock.advance(by: TextTyping.holdPatience)
      #expect(channel.calls == [.commit("h", 0)])
      #expect(view.inputContext == nil)
      #expect(held(calls) == 1)
      // Return may mean something else in the next field, so Android gets the key.
      #expect(!view.typeText(with: try press(kVK_Return, "\r")))
      inputSettles()
      #expect(view.inputContext != nil)
      #expect(held(calls) == 0)
    }

    @Test(arguments: [false, true])
    func lettersStillWaitingAreDroppedWhenTheWindowLosesTheKeyboard(
      editorChanged: Bool
    ) throws {
      let us: LayoutKeys.Layout = try #require(LayoutKeys.Layout.named("com.apple.keylayout.US"))
      view.passwordLayout = us
      focusEditor()
      #expect(view.sendKey(with: try press(kVK_Tab, "\t")))
      #expect(view.typeText(with: try press(kVK_ANSI_H, "x")))
      if editorChanged { focusEditor(bank) }
      view.releaseInput()
      #expect(channel.calls.isEmpty)

      // A paused guest gets nothing. The release of Tab was a second question.
      inputSettles()
      inputSettles()
      #expect(!view.typing.isUnsure)
      #expect(view.sendKey(with: try press(kVK_Tab, "\t")))
      #expect(view.typeText(with: try press(kVK_ANSI_I, "x")))
      view.isInputEnabled = false
      #expect(channel.calls.isEmpty)
    }

    // The next four go through AppKit's own text input system, as a real key press does. They
    // are skipped while an input method such as Pinyin is selected on the Mac that runs them,
    // because it would take the letters for itself.

    @Test(.enabled("needs a plain keyboard layout", usesKeyboardLayout))
    func aPressThatTypesBecomesTextAndAndroidGetsNoKey() throws {
      focusEditor()
      #expect(view.typeText(with: try press(kVK_ANSI_A, "a")))
      #expect(view.typeText(with: try press(kVK_ANSI_A, "A", .shift)))
      #expect(view.typeText(with: try press(kVK_Space, " ")))
      #expect(view.typeText(with: try press(kVK_ANSI_Keypad5, "5", .numericPad)))
      #expect(
        channel.calls == [.commit("a", 0), .commit("A", 0), .commit(" ", 0), .commit("5", 0)])
    }

    @Test(.enabled("needs a plain keyboard layout", usesKeyboardLayout))
    func pressesThatTypeNothingStayKeys() throws {
      focusEditor()
      let navigation: NSEvent.ModifierFlags = [.function, .numericPad]
      let presses = [
        try press(kVK_LeftArrow, "\u{F702}", navigation),
        try press(kVK_UpArrow, "\u{F700}", navigation),
        try press(kVK_Home, "\u{F729}", .function),
        try press(kVK_PageDown, "\u{F72D}", .function),
        try press(kVK_Help, "\u{F746}", .function),
        try press(kVK_ForwardDelete, "\u{F728}", .function),
        try press(kVK_Delete, "\u{7F}"),
        try press(kVK_Tab, "\t"),
        try press(kVK_Tab, "\u{19}", .shift),
        try press(kVK_Escape, "\u{1B}"),
        // Return makes a new line in this editor, so it wants the key too.
        try press(kVK_Return, "\r"),
        try press(kVK_ANSI_KeypadEnter, "\u{3}", .numericPad),
        try press(kVK_LeftArrow, "\u{F702}", navigation.union(.option)),
        // Never offered to the text system at all.
        try press(kVK_ANSI_A, "\u{1}", .control),
        try press(kVK_F5, "\u{F708}", .function),
      ]
      for event in presses {
        #expect(!view.typeText(with: event), "key code \(event.keyCode)")
      }
      #expect(channel.calls.isEmpty)
    }

    @Test(.enabled("needs a plain keyboard layout", usesKeyboardLayout))
    func returnActsOnAnEditorThatNamesAnAction() throws {
      focusEditor(search)
      #expect(view.typeText(with: try press(kVK_ANSI_C, "c")))
      #expect(view.typeText(with: try press(kVK_Return, "\r")))
      inputSettles()
      #expect(view.typeText(with: try press(kVK_ANSI_KeypadEnter, "\u{3}", .numericPad)))
      inputSettles()
      // With Shift it is the app's business, as on any hardware keyboard.
      #expect(!view.typeText(with: try press(kVK_Return, "\r", .shift)))
      #expect(channel.calls == [.commit("c", 0), .action(3), .action(3)])
    }

    @Test(.enabled("needs a plain keyboard layout", usesKeyboardLayout))
    func withoutAnEditorNoPressIsOfferedToTheTextSystem() throws {
      #expect(!view.typeText(with: try press(kVK_ANSI_A, "a")))
      focusEditor()
      view.textInputEditorLost()
      #expect(!view.typeText(with: try press(kVK_ANSI_A, "a")))
      #expect(channel.calls.isEmpty)
    }

    @Test func androidMovingTheCaretEndsACompositionItNoLongerHas() {
      focusEditor()
      view.setMarkedText(
        "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noRange)
      view.textInputDisplaced(through: 1, composing: true)
      #expect(view.hasMarkedText())
      view.textInputDisplaced(through: 1, composing: false)
      #expect(!view.hasMarkedText())
      #expect(channel.calls == [.compose("ni", 2..<2, 0), .finish])
    }
  }

  @Suite("The view's touches")
  @MainActor
  struct InputViewTouchTests {
    private let engine: StandInEngine
    private let view: InputView

    init() throws {
      engine = try StandInEngine()
      view = InputView(
        frame: NSRect(x: 0, y: 0, width: 100, height: 200), display: 3,
        control: try EngineControl(socketPath: engine.path))
    }

    /// A covered window keeps its last picture while its touches wait for the next frame.
    /// VoiceOver still has to find Android's elements on that picture.
    @Test func thePictureKeepsItsPlaceWhileTouchesWait() {
      #expect(view.pictureRect == .zero)
      let size = CGSize(width: 1_000, height: 1_000)
      view.sourceSize = size
      view.pictureSize = size
      // A square picture in a view 100 wide and 200 high.
      let placed = CGRect(x: 0, y: 50, width: 100, height: 100)
      #expect(view.videoRect == placed && view.pictureRect == placed)

      view.sourceSize = .zero
      #expect(view.videoRect == .zero)
      #expect(view.pictureRect == placed && view.pictureSize == size)

      // The display is gone, and so is its picture.
      view.pictureSize = .zero
      #expect(view.pictureRect == .zero)
    }

    /// A game that holds the mouse uses every click itself, so nobody can click first to type.
    @Test func aFingerOfTheGameControlsLetsTheWindowType() {
      let window = KeyWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 200), styleMask: [.borderless],
        backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentView?.addSubview(view)
      #expect(window.makeFirstResponder(view))
      let clicks = Recorder<Void>()
      view.onContentClick = { clicks.values.append(()) }
      let finger = TouchContact(id: 2, x: 0.5, y: 0.5)

      #expect(!view.isFocusedForTyping)
      view.setGameContacts([])
      #expect(!view.isFocusedForTyping)
      view.setGameContacts([finger])
      #expect(view.isFocusedForTyping)
      view.setGameContacts([finger])
      #expect(clicks.values.count == 1)

      // Each switch to the window needs a new one, as with a click.
      view.releaseInput()
      view.setGameContacts([])
      #expect(!view.isFocusedForTyping)
      window.isKey = false
      view.setGameContacts([finger])
      window.isKey = true
      #expect(!view.isFocusedForTyping)
      view.isInputEnabled = false
      view.setGameContacts([finger])
      view.isInputEnabled = true
      #expect(!view.isFocusedForTyping)
      view.removeFromSuperview()
    }

    /// The engine replaces a display's whole set of contacts with each command.
    @Test func theFingersOfTheGameControlsGoOutAsOneSet() async throws {
      let stick = TouchContact(id: 2, x: 0.5, y: 0.25)
      let button = TouchContact(id: 3, x: 1, y: 0)
      view.setGameContacts([stick, button])
      view.setGameContacts([button])
      view.setGameContacts([])
      #expect(
        try await engine.lines(3)
          == ["touch 3 2:16384:8192 3:32767:0", "touch 3 3:32767:0", "touch 3"])
    }
  }

  /// Whether the Mac's current input source is a keyboard layout and not an input method.
  @Sendable private func usesKeyboardLayout() async -> Bool {
    await MainActor.run {
      guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
        let type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType)
      else { return false }
      let kind = Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue()
      return kind == kTISTypeKeyboardLayout
    }
  }

  /// Says that it is the key window. A test process may not get one.
  private final class KeyWindow: NSWindow {
    var isKey = true
    override var isKeyWindow: Bool { isKey }
  }

#endif

  // Swift Testing cannot call a mutating method inside `#expect`, so the tests reach the two
  // structs through these.

  private final class Document {
    private var composer = TextComposer()

    var hasMarkedText: Bool { composer.hasMarkedText }
    var markedRange: NSRange { composer.markedRange }
    var selectedRange: NSRange { composer.selectedRange }
    func substring(in range: NSRange) -> (text: String, range: NSRange)? {
      composer.substring(in: range)
    }
    func insert(_ text: String, replacing range: NSRange) -> [TextComposer.Edit] {
      composer.insert(text, replacing: range)
    }
    func mark(_ text: String, selection: NSRange, replacing range: NSRange)
      -> [TextComposer.Edit]
    {
      composer.mark(text, selection: selection, replacing: range)
    }
    func unmark() -> [TextComposer.Edit] { composer.unmark() }
    func abandonMarkedText() -> [TextComposer.Edit] { composer.abandonMarkedText() }
    func sent(through sequence: UInt64) { composer.sent(through: sequence) }
    func displaced(through sequence: UInt64) { composer.displaced(through: sequence) }
    func forget() { composer.forget() }
  }

#if canImport(AppKit)
  /// Listens where the engine would and collects the lines the view sends.
  private final class StandInEngine: @unchecked Sendable {
    let path: String
    private let folder: URL
    private let listener: Int32

    init() throws {
      folder = FileManager.default.temporaryDirectory.appending(
        path: "engine-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      path = folder.appending(path: "control.sock").path
      listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let bytes = Array(path.utf8)
      guard listener >= 0, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        throw POSIXError(.ENAMETOOLONG)
      }
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
      let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard bound == 0, listen(listener, 1) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }

    deinit {
      close(listener)
      try? FileManager.default.removeItem(at: folder)
    }

    /// The first `count` lines from the view. The engine answers none of them.
    func lines(_ count: Int) async throws -> [String] {
      try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread { [self] in
          // One deadline for both a missing connection and a partial command.
          // Poll alone cannot guarantee that accept will still find a client.
          let deadline = DispatchTime.now() + .seconds(45)
          func readable(_ fd: Int32) -> Bool {
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while true {
              let now = DispatchTime.now()
              guard now < deadline else { return false }
              let left = deadline.uptimeNanoseconds - now.uptimeNanoseconds
              let ready = poll(&item, 1, Int32((left + 999_999) / 1_000_000))
              if ready < 0 && errno == EINTR { continue }
              return ready > 0
            }
          }
          guard fcntl(listener, F_SETFL, O_NONBLOCK) == 0, readable(listener) else {
            return continuation.resume(throwing: POSIXError(.ETIMEDOUT))
          }
          let connection = accept(listener, nil, nil)
          guard connection >= 0 else {
            return continuation.resume(throwing: POSIXError(.ECONNABORTED))
          }
          defer { close(connection) }
          var received: [UInt8] = []
          var buffer = [UInt8](repeating: 0, count: 256)
          while received.filter({ $0 == 10 }).count < count {
            guard readable(connection) else {
              return continuation.resume(throwing: POSIXError(.ETIMEDOUT))
            }
            let read = recv(connection, &buffer, buffer.count, MSG_DONTWAIT)
            if read < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard read > 0 else {
              return continuation.resume(throwing: POSIXError(.ECONNRESET))
            }
            received += buffer[..<read]
          }
          let text = String(decoding: received, as: UTF8.self)
          continuation.resume(returning: text.split(separator: "\n").prefix(count).map(String.init))
        }
      }
    }
  }
#endif
