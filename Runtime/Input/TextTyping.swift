import AppKit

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
  private var deadline: Task<Void, Never>?
  /// Set while the Mac's input method is told to drop its open text. Some input methods
  /// answer that by committing the text, which by then may land in another editor.
  private var isDiscarding = false

  /// Mac key codes whose press went to the text system, until they are released.
  var textKeys: Set<UInt16> = []

  /// The key press that the text system is looking at right now.
  struct Press {
    let modifiers: NSEvent.ModifierFlags
    /// The text system handed the key back. Android should get it as a key.
    var wantsKey = false
  }
  var press: Press?

  /// Sends a key to the engine.
  var postKey: (KeyGate.Key) -> Void = { _ in }
  /// Tells the Mac's input method to drop the text it has open.
  var discardMarkedText: () -> Void = {}
  /// An editor took input where there was none, or the last one lost it.
  var editorPresenceChanged: () -> Void = {}
  /// The caret, or the document it belongs to, changed.
  var caretChanged: () -> Void = {}

  /// Text goes through the input method only while this holds. Otherwise every key is a key.
  var hasEditor: Bool { editor != nil && channel != nil }
  var isComposing: Bool { composer.hasMarkedText }

  // MARK: - From the guest

  func editorChanged(_ new: TextInputEditor, restarted: Bool) {
    let had = hasEditor
    dropMarkedText()
    if restarted, had {
      // The app changed its own text. It keeps what was being composed as ordinary text.
      send(composer.abandonMarkedText())
    } else {
      composer = TextComposer()
      caret = nil
    }
    editor = new
    if hasEditor != had { editorPresenceChanged() }
    caretChanged()
  }

  func editorLost() {
    guard editor != nil else { return }
    dropMarkedText()
    composer = TextComposer()
    editor = nil
    caret = nil
    releaseKeys()
    editorPresenceChanged()
  }

  func caretMoved(to caret: TextCaret?) {
    guard editor != nil, caret != self.caret else { return }
    self.caret = caret
    caretChanged()
  }

  /// Android has dealt with the operations up to `sequence`.
  func applied(through sequence: UInt64) {
    gate.applied(through: sequence).forEach(postKey)
    if !gate.isHolding {
      deadline?.cancel()
      deadline = nil
    }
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
    guard let editor, let channel, !isDiscarding else { return }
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
        record(channel.performEditorAction(action))
      } else {
        record(channel.sendKey(AndroidText.enter, metaState: 0))
      }
      return
    }
    send(composer.insert(text, replacing: range))
  }

  func mark(_ text: String, selection: NSRange, replacing range: NSRange) {
    guard hasEditor, !isDiscarding else { return }
    let text = Self.pieces(of: text).first ?? ""
    send(composer.mark(text, selection: selection, replacing: range))
  }

  func unmark() {
    guard !isDiscarding else { return }
    send(composer.unmark())
  }

  func command(_ selector: Selector) {
    guard !isDiscarding else { return }
    guard let editor, let channel else {
      press?.wantsKey = true
      return
    }
    switch TextKeyRouter.command(selector, modifiers: press?.modifiers, editor: editor) {
    case .key:
      press?.wantsKey = true
    case .editorAction(let action):
      interrupt()
      record(channel.performEditorAction(action))
    case .androidKey(let code):
      interrupt()
      record(channel.sendKey(code, metaState: 0))
    case .ignore:
      break
    }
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
    if gate.admit(key) { return postKey(key) }
    guard deadline == nil else { return }
    deadline = Task { [weak self] in
      try? await Task.sleep(for: KeyGate.patience)
      guard !Task.isCancelled, let self else { return }
      self.deadline = nil
      self.releaseKeys()
    }
  }

  /// Stops waiting for Android and sends the held keys.
  func releaseKeys() {
    deadline?.cancel()
    deadline = nil
    gate.releaseAll().forEach(postKey)
  }

  // MARK: - Sending

  private func send(_ edits: [TextComposer.Edit]) {
    guard let channel else { return }
    var last: UInt64 = 0
    for edit in edits {
      switch edit {
      case .commit(let text, let replacing):
        var replacing = replacing
        for piece in Self.pieces(of: text) {
          last = channel.commit(piece, replacing: replacing)
          replacing = 0
        }
      case .compose(let text, let selection, let replacing):
        last = channel.compose(text, selection: selection, replacing: replacing)
      case .finish:
        last = channel.finishComposing()
      case .delete(let units):
        last = channel.delete(before: units)
      }
      guard last != 0 else {
        // The guest is gone, so none of this reached Android.
        composer = TextComposer()
        return
      }
    }
    composer.sent(through: last)
    record(last)
  }

  private func record(_ sequence: UInt64) {
    if sequence != 0 { gate.sent(sequence) }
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
