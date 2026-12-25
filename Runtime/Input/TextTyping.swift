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
    didSet { if channel == nil { editorLost() } }
  }

  private(set) var editor: TextInputEditor?
  private(set) var composer = TextComposer()
  private(set) var caret: TextCaret?
  private var gate = KeyGate()
  /// Cancels the wait for Android to deal with the text before a key.
  private var deadline: Delay.Action?
  var delay = Delay.realTime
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
  var usesTextSystem: Bool { hasEditor && editor?.isPassword == false }
  var isComposing: Bool { composer.hasMarkedText }

  // MARK: - From the guest

  func editorChanged(_ new: TextInputEditor, restarted: Bool) {
    let had = hasEditor
    let usedTextSystem = usesTextSystem
    // The last change to the open text may still be on its way, and then it opens that text in
    // this editor. Whatever is typed next would replace it. An editor without open text does
    // nothing with this.
    let finish: [TextComposer.Edit] = composer.hasMarkedText ? [.finish] : []
    dropMarkedText()
    if restarted, had {
      // The app changed its own text. It keeps what was being composed as ordinary text.
      send(finish + composer.abandonMarkedText())
    } else {
      send(finish)
      composer = TextComposer()
      caret = nil
    }
    editor = new
    if usesTextSystem != usedTextSystem { editorPresenceChanged() }
    caretChanged()
    editorDidChange()
  }

  func editorLost() {
    guard editor != nil else { return }
    let usedTextSystem = usesTextSystem
    dropMarkedText()
    composer = TextComposer()
    editor = nil
    caret = nil
    releaseKeys()
    gate.forgetKeys()
    if usedTextSystem { editorPresenceChanged() }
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
  }

  /// Something other than these operations moved the Android caret. `composing` says whether
  /// the editor still has the composing text.
  func displaced(through sequence: UInt64, composing: Bool) {
    composer.displaced(through: sequence)
    guard composer.hasMarkedText, !composing else { return }
    dropMarkedText()
    send(composer.unmark())
    composer.forget()
  }

  // MARK: - From the text system

  func insert(_ text: String, replacing range: NSRange) {
    // Only the keyboard types into a password field. See `type`.
    guard let editor, channel != nil, !isDiscarding, !editor.isPassword else { return }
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
    if editor.isPassword, press == nil { return }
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
    gate.add(.key(key))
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
      case .finish:
        operations.append(.finish)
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
        postKey(key)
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
    case .finish:
      return channel.finishComposing()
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
