import Foundation

#if canImport(AppKit)
  import AppKit
#endif

/// What `InputView` knows about typing text into Android: the editor that has input on its
/// display, what the Mac has typed there, and the keys that wait behind that text.
///
/// It turns the calls macOS's text input system makes on the view into operations for the
/// guest. It has no view of its own, so tests can drive it with a stand-in channel.
@MainActor
final class TextTyping {
  var channel: (any TextInputChannel)? {
    didSet {
      guard channel == nil else { return }
      editorLost()
      rawPasswordChanged(false)
    }
  }

  private(set) var editor: TextInputEditor?
  /// A successful accessibility press still needs the input method to
  /// confirm where the next letter will go.
  private struct AccessibilityField {
    let display: Int
    let password: Bool
    var confirmed = false

    func matches(_ editor: TextInputEditor) -> Bool {
      editor.display == display && editor.inputType != 0 && editor.isPassword == password
    }
  }
  private var accessibilityField: AccessibilityField?
  var hasAccessibilityTyping: Bool { accessibilityField?.confirmed == true }
  var accessibilityTypingChanged: (Bool) -> Void = { _ in }
  /// There is no editor, but the keys go into a password, such as the one of the lock screen.
  private(set) var takesRawPassword = false
  private(set) var composer = TextComposer()
  private(set) var caret: TextCaret?
  private var gate = KeyGate()
  /// InputView counts queued keys as down. The engine only sees keys that leave the gate.
  private enum KeyPress { case sent, discarded }
  private var keyPresses: [UInt16: KeyPress] = [:]
  /// Cancels the wait for Android to deal with the text before a key.
  private var deadline: Delay.Action?
  var delay = Delay.realTime
  private var doubt = InputDoubt()
  /// Presses that wait to hear which editor has input, and what was pressed after them.
  private var held: [Held] = []
  private var isReplaying = false
  private var holdEnd: Delay.Action?
  /// A click is under way or on its way to the app, so it is too early to ask about it.
  private var isPointerBusy = false
  private var pointerTravel: Delay.Action?

  private struct Held {
    /// The press may type, so it has to wait. Others only keep their place behind one.
    let waits: () -> Bool
    let run: () -> Void
  }

  /// A press waits this long at most to hear which editor has input. The guest's own waits, for
  /// a key and for the next editor, add up to 350 ms.
  static let holdPatience = Duration.milliseconds(500)
  /// A click gets this long to reach the app before the guest is asked about it. The guest gives
  /// a key the same time.
  static let clickTravel = Duration.milliseconds(100)
  /// Set while the Mac's input method is told to drop its open text. Some input methods
  /// answer that by committing the text, which by then may land in another editor.
  private var isDiscarding = false

  /// Mac key codes whose press went to the text system, until they are released.
  var textKeys: Set<UInt16> = []

  /// The key press that the text system is looking at right now.
  struct Press {
    #if canImport(AppKit)
      let modifiers: NSEvent.ModifierFlags
    #endif
    /// The text system handed the key back. Android should get it as a key.
    var wantsKey = false
  }
  var press: Press?

  /// Sends a key to the engine.
  var postKey: (KeyGate.Key) -> Void = { _ in }
  /// Sends a step of a click to the engine.
  var postTouch: (KeyGate.Touch) -> Void = { _ in }
  /// Tells the Mac's input method to drop the text it has open.
  var discardMarkedText: () -> Void = {}
  /// The text input system started or stopped typing here. See `usesTextSystem`.
  var editorPresenceChanged: () -> Void = {}
  /// Any change of editor, including its loss.
  var editorDidChange: () -> Void = {}
  /// The caret, or the document it belongs to, changed.
  var caretChanged: () -> Void = {}

  /// Text goes through the input method only while this holds. Otherwise every key is a key.
  var hasEditor: Bool { editor != nil && channel != nil }
  /// macOS's text input system types here. It does not for a password: an input method,
  /// dictation or the emoji picker would see or supply what is typed. See `LayoutKeys`.
  /// Nor does it while the guest takes too long to say which editor has input.
  var usesTextSystem: Bool { hasEditor && editor?.isPassword == false && !doubt.isBlind }
  /// The keyboard layout alone types here, because the field takes a password or may do so.
  var typesPassword: Bool { hasEditor && (editor?.isPassword == true || doubt.isBlind) }
  /// Input may have moved, and the guest has yet to say where.
  var isUnsure: Bool { hasEditor && doubt.isOpen }
  /// The answer took too long.
  var isBlind: Bool { hasEditor && doubt.isBlind }
  var isComposing: Bool { composer.hasMarkedText }

  /// The press and the editor change travel on separate sockets. Ask the
  /// guest to settle the editor, including when it already looks right.
  func activateAccessibilityField(display: Int, password: Bool) {
    cancelAccessibilityTyping()
    guard channel != nil, !takesRawPassword else { return }
    interrupt()
    accessibilityField = AccessibilityField(display: display, password: password)
    inputMayMove()
  }

  func cancelAccessibilityTyping() {
    let wasTyping = hasAccessibilityTyping
    accessibilityField = nil
    if wasTyping {
      discardPendingInput()
      accessibilityTypingChanged(false)
    }
  }

  /// A real click takes over the keyboard and keeps the usual ordering
  /// between the text already typed and the touch.
  func clickedContent() { accessibilityField = nil }

  private func discardHeld() {
    holdEnd?()
    holdEnd = nil
    held = []
  }

  /// A lost target must not flush waiting text or touches into a new one.
  func discardPendingInput() {
    discardHeld()
    pointerTravel?()
    pointerTravel = nil
    isPointerBusy = false
    stopWaiting()
    gate.giveUp()
    while let next = gate.next(namingKeys: false) {
      guard case .key(let key) = next.item else { continue }
      if key.isDown {
        // A discarded repeat does not cancel a press that reached the engine.
        if keyPresses[key.code] == nil { keyPresses[key.code] = .discarded }
      } else if keyPresses.removeValue(forKey: key.code) == .sent {
        postKey(key)
      }
    }
    gate = KeyGate()
    let wasBlind = isBlind
    doubt = InputDoubt()
    dropMarkedText()
    composer = TextComposer()
    if wasBlind { blindnessChanged() }
  }

  // MARK: - From the guest

  func editorChanged(_ new: TextInputEditor, restarted: Bool) {
    if let field = accessibilityField,
      !field.matches(new) || (field.confirmed && (!restarted || editor?.package != new.package))
    {
      cancelAccessibilityTyping()
    }
    let had = hasEditor
    let usedTextSystem = usesTextSystem
    // The last change to the open text may still be on its way, and then it opens that text in
    // this editor. Whatever is typed next would replace it. An editor without open text does
    // nothing with this.
    dropMarkedText()
    if restarted, had {
      // The app changed its own text. It keeps what was being composed as ordinary text.
      send(composer.abandonMarkedText())
    } else {
      if composer.hasMarkedText { send([.finish(suffix: false)]) }
      composer = TextComposer()
      caret = nil
    }
    editor = new
    takesRawPassword = false
    if usesTextSystem != usedTextSystem { editorPresenceChanged() }
    caretChanged()
    editorDidChange()
    // The activation may have arrived before the first editor on this port.
    if accessibilityField?.confirmed == false, !doubt.isOpen { inputMayMove() }
  }

  func editorLost() {
    cancelAccessibilityTyping()
    guard editor != nil else { return }
    let usedTextSystem = usesTextSystem
    dropMarkedText()
    composer = TextComposer()
    editor = nil
    caret = nil
    releaseKeys()
    gate.forgetKeys()
    doubt = InputDoubt()
    if usedTextSystem { editorPresenceChanged() }
    editorDidChange()
    // Without an editor each of them is a key.
    replayHeld()
  }

  func rawPasswordChanged(_ takes: Bool) {
    guard takes != takesRawPassword else { return }
    if takes { cancelAccessibilityTyping() }
    takesRawPassword = takes
    editorDidChange()
  }

  func caretMoved(to caret: TextCaret?) {
    guard editor != nil, caret != self.caret else { return }
    self.caret = caret
    caretChanged()
  }

  /// Android has dealt with the operations up to `sequence`.
  func applied(through sequence: UInt64) {
    gate.applied(through: sequence)
    // The wait starts over for whatever is held next.
    stopWaiting()
    drain()
    let wasBlind = isBlind
    if doubt.answered(through: sequence) {
      if wasBlind { blindnessChanged() }
      if let field = accessibilityField, !field.confirmed {
        if let editor, hasEditor, !takesRawPassword, field.matches(editor) {
          accessibilityField?.confirmed = true
          accessibilityTypingChanged(true)
        } else {
          cancelAccessibilityTyping()
        }
      }
      replayHeld()
    } else {
      askWhetherSettled()
    }
  }

  /// Something other than these operations moved the Android caret. `composing` says whether
  /// the editor still has the composing text.
  func displaced(through sequence: UInt64, composing: Bool) {
    composer.displaced(through: sequence)
    // While a mark is open, its latest update is the last edit. An earlier move cannot end it.
    guard composer.hasMarkedText, !composing, !gate.hasEdit(after: sequence) else { return }
    dropMarkedText()
    send(composer.abandonMarkedText())
    composer.forget()
  }

  // MARK: - From the text system

  func insert(_ text: String, replacing range: NSRange) {
    // Only the keyboard types into a password field. See `type`.
    guard let editor, usesTextSystem, !isDiscarding else { return }
    if press != nil, !text.isEmpty,
      text.unicodeScalars.allSatisfy({ (0xF700...0xF8FF).contains($0.value) })
    {
      // AppKit's private codes for keys such as Insert. They are keys, not text.
      press?.wantsKey = true
      return
    }
    guard text != "\n", text != "\r" else {
      // Return that arrives as text, as dictation's "new line" does.
      interrupt()
      if let action = editor.returnAction {
        emit([.action(action)])
      } else {
        emit([.key(AndroidText.enter, meta: 0)])
      }
      return
    }
    send(composer.insert(text, replacing: range))
  }

  func mark(_ text: String, selection: NSRange, replacing range: NSRange) {
    guard usesTextSystem, !isDiscarding else { return }
    let text = Self.pieces(of: text).first ?? ""
    send(composer.mark(text, selection: selection, replacing: range))
  }

  func unmark() {
    guard !isDiscarding else { return }
    send(composer.unmark())
  }

  #if canImport(AppKit)
  func command(_ selector: Selector) {
    guard !isDiscarding else { return }
    guard let editor, channel != nil else {
      press?.wantsKey = true
      return
    }
    // A command without a key press comes from dictation, which has no place in a password.
    if typesPassword, press == nil { return }
    switch TextKeyRouter.command(selector, modifiers: press?.modifiers, editor: editor) {
    case .key:
      press?.wantsKey = true
    case .editorAction(let action):
      interrupt()
      emit([.action(action)])
    case .androidKey(let code):
      interrupt()
      emit([.key(code, meta: 0)])
    case .ignore:
      break
    }
  }
  #endif

  /// Types text that came straight from the keyboard layout, for a password field. None of
  /// it is kept here, so nothing can ask for it back.
  func type(_ text: String) {
    guard hasEditor, !text.isEmpty else { return }
    emit(Self.pieces(of: text).map { .commit($0, replacing: 0) })
  }

  // MARK: - Keys and clicks

  /// The next editor may already have input. Drop presses still waiting for confirmation.
  func focusLost() {
    discardHeld()
    interrupt()
  }

  /// A click, or a key that may edit the text or move the caret, is about to reach Android.
  /// The open text stays as it is, as it does when you click away in a Mac text view.
  func interrupt() {
    guard hasEditor else { return }
    if composer.hasMarkedText {
      dropMarkedText()
      send(composer.unmark())
    }
    composer.forget()
  }

  private func dropMarkedText() {
    guard composer.hasMarkedText else { return }
    isDiscarding = true
    discardMarkedText()
    isDiscarding = false
  }

  /// Sends a key to the engine once Android has dealt with the text typed before it.
  func post(_ key: KeyGate.Key) {
    // Ignore the view's release before the gate names it to the guest.
    // After a reconnect the next event may be a fresh press instead.
    if keyPresses[key.code] == .discarded {
      keyPresses[key.code] = nil
      if !key.isDown { return }
    }
    gate.add(.key(key))
    drain()
    if InputDoubt.canMoveInput(key) { inputMayMove() }
  }

  /// Sends a step of a click once Android has dealt with the text typed before it.
  func post(_ touch: KeyGate.Touch) {
    if case .down = touch { pointerPressed() }
    gate.add(.touch(touch))
    drain()
  }

  /// Stops waiting for Android and sends everything that is held, in order.
  func releaseKeys() {
    while gate.isHolding {
      gate.giveUp()
      release()
    }
    stopWaiting()
  }

  // MARK: - Which editor has input

  /// A key, a click or an editor action went out, and input may be somewhere else after it.
  /// Open text says that it is not. A question would also finish that text in Android.
  private func inputMayMove() {
    guard hasEditor, !isComposing else { return }
    doubt.open()
    askWhetherSettled()
  }

  /// One question at a time is enough while nobody types. A press that waits asks at once.
  private func askWhetherSettled() {
    guard hasEditor, !isComposing, !isPointerBusy, doubt.needsQuestion,
      !doubt.isWaitingForAnswer || !held.isEmpty
    else { return }
    doubt.willAsk()
    gate.add(.operation(.settle, closes: false))
    drain()
  }

  /// A click started. It can move input when the finger goes down and when it lifts.
  private func pointerPressed() {
    pointerTravel?()
    pointerTravel = nil
    isPointerBusy = true
    inputMayMove()
  }

  /// The view lifted the pointer itself. Even a click still waiting for text
  /// belongs to the old layout. The view will no longer send its mouse up.
  func pointerLifted() {
    gate.discardTouches()
    drain()
    waitForClickToReachAndroid()
  }

  private func waitForClickToReachAndroid() {
    guard isPointerBusy, pointerTravel == nil else { return }
    pointerTravel = delay.start(Self.clickTravel) { [weak self] in
      guard let self else { return }
      self.pointerTravel = nil
      self.isPointerBusy = false
      self.askWhetherSettled()
    }
  }

  private var mustWait: Bool { isUnsure && !isBlind }

  /// Keeps `run` for later if it `waits` for an editor, or if something before it does. Returns
  /// false if it can happen now.
  func hold(waits: Bool, _ run: @escaping () -> Void) -> Bool {
    hold(checking: { waits }, run)
  }

  /// An earlier press can change whether a queued repeat types into an editor.
  func hold(checking waits: @escaping () -> Bool, _ run: @escaping () -> Void) -> Bool {
    if isReplaying {
      // Releasing a raw key during replay can move input again. Keep the
      // current press ahead of its release until the guest answers.
      guard mustWait && waits() else { return false }
      held.insert(Held(waits: waits, run: run), at: 0)
      return true
    }
    guard !held.isEmpty || (mustWait && waits()) else { return false }
    held.append(Held(waits: waits, run: run))
    askWhetherSettled()
    if holdEnd == nil { startHold() }
    return true
  }

  /// Stops waiting for the guest. What was held is typed by the keyboard layout, as into a
  /// password field, until the guest says which editor has input.
  func releaseHeld() {
    guard !held.isEmpty else { return }
    let wasBlind = isBlind
    doubt.goBlind()
    if isBlind != wasBlind { blindnessChanged() }
    replayHeld()
  }

  private func startHold() {
    holdEnd = delay.start(Self.holdPatience) { [weak self] in
      guard let self else { return }
      self.holdEnd = nil
      self.releaseHeld()
    }
  }

  /// Does what was held, in order, up to a press that has to wait again.
  private func replayHeld() {
    guard !isReplaying else { return }
    isReplaying = true
    while let first = held.first, !(mustWait && first.waits()) {
      held.removeFirst()
      first.run()
    }
    isReplaying = false
    holdEnd?()
    holdEnd = nil
    guard !held.isEmpty else { return }
    askWhetherSettled()
    startHold()
  }

  private func blindnessChanged() {
    guard editor?.isPassword == false else { return }
    editorPresenceChanged()
    editorDidChange()
  }

  // MARK: - Sending

  private func send(_ edits: [TextComposer.Edit]) {
    var operations: [TextOperation] = []
    for edit in edits {
      switch edit {
      case .commit(let text, let replacing):
        var replacing = replacing
        for piece in Self.pieces(of: text) {
          operations.append(.commit(piece, replacing: replacing))
          replacing = 0
        }
      case .compose(let text, let selection, let replacing):
        operations.append(.compose(text, selection: selection, replacing: replacing))
      case .finish(let suffix):
        operations.append(.finish(suffix: suffix))
      case .delete(let units):
        operations.append(.delete(units))
      }
    }
    emit(operations)
  }

  /// Every operation leaves through here, so that `KeyGate` can keep it in order with keys.
  private func emit(_ operations: [TextOperation]) {
    for (index, operation) in operations.enumerated() {
      gate.add(.operation(operation, closes: index == operations.count - 1))
    }
    drain()
    let moves = operations.contains {
      switch $0 {
      case .action, .key: true
      default: false
      }
    }
    if moves { inputMayMove() }
  }

  private func drain() {
    release()
    guard gate.isHolding else { return stopWaiting() }
    guard deadline == nil else { return }
    deadline = delay.start(KeyGate.patience) { [weak self] in
      guard let self else { return }
      self.deadline = nil
      self.gate.giveUp()
      self.drain()
    }
  }

  private func stopWaiting() {
    deadline?()
    deadline = nil
  }

  /// Sends what the gate lets go: keys to the engine, operations to the guest.
  private func release() {
    while let next = gate.next(namingKeys: hasEditor) {
      switch next.item {
      case .key(let key):
        keyPresses[key.code] = key.isDown ? .sent : nil
        postKey(key)
      case .touch(let touch):
        postTouch(touch)
        // Another press can already be waiting behind this mouse up.
        if touch == .up, !gate.hasTouches { waitForClickToReachAndroid() }
      case .operation(.settle, _):
        // Keys need not wait for the answer. They cannot overtake a question.
        doubt.ask(perform(.settle, after: next))
      case .operation(let operation, let closes):
        let sequence = perform(operation, after: next)
        guard sequence != 0 else {
          // The guest is gone, so none of this reached Android.
          composer = TextComposer()
          continue
        }
        gate.sent(sequence)
        if closes { composer.sent(through: sequence) }
      }
    }
  }

  private func perform(_ operation: TextOperation, after release: KeyGate.Release) -> UInt64 {
    guard let channel else { return 0 }
    if !release.keys.isEmpty { channel.keysSent(release.keys, skipped: release.skipped) }
    switch operation {
    case .commit(let text, let replacing):
      return channel.commit(text, replacing: replacing)
    case .compose(let text, let selection, let replacing):
      return channel.compose(text, selection: selection, replacing: replacing)
    case .finish(let suffix):
      return channel.finishComposing(restoringSuffix: suffix)
    case .settle:
      return channel.settle()
    case .delete(let units):
      return channel.delete(before: units)
    case .action(let action):
      return channel.performEditorAction(action)
    case .key(let code, let meta):
      return channel.sendKey(code, metaState: meta)
    }
  }

  /// Splits text so that each piece fits in one operation, without cutting a character.
  static func pieces(of text: String, limit: Int = AndroidText.maxText) -> [String] {
    guard text.utf16.count > limit else { return [text] }
    var pieces: [String] = []
    var piece = ""
    var count = 0
    for character in text {
      let units = character.utf16.count
      if count + units > limit, !piece.isEmpty {
        pieces.append(piece)
        piece = ""
        count = 0
      }
      piece.append(character)
      count += units
    }
    pieces.append(piece)
    return pieces
  }
}
