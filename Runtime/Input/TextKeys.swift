import AppKit
import Carbon.HIToolbox

/// Decides which key presses macOS's text input system gets to see, and what becomes of the
/// commands it hands back.
enum TextKeyRouter {
  struct Press: Equatable {
    var keyCode: UInt16
    var modifiers: NSEvent.ModifierFlags
    var isRepeat = false
  }

  struct State: Equatable {
    /// An Android editor has input on this display and the guest is connected.
    var hasEditor = false
    /// The Mac's input method has text open.
    var isComposing = false
    /// This key is down in Android as a key.
    var isHeldAsKey = false
    /// The press of this key went to the text system.
    var isHeldAsText = false
  }

  enum Route: Equatable {
    /// The engine's keyboard, as without an editor.
    case key
    /// `interpretKeyEvents`. The key reaches Android as a key only if the text system hands
    /// it back as a command.
    case text
  }

  static func route(_ press: Press, _ state: State) -> Route {
    guard state.hasEditor else { return .key }
    // Android repeats a held key itself. It stays a key until it is released.
    if state.isHeldAsKey { return .key }
    // The input method owns the whole keyboard while it composes: arrows move through its
    // candidates, Return accepts and Escape cancels.
    if state.isComposing { return .text }
    // A repeat of a press that was made before the editor took input.
    if press.isRepeat && !state.isHeldAsText { return .key }
    // Control and Command make Android shortcuts. Option stays, for the characters it types.
    if !press.modifiers.isDisjoint(with: [.control, .command]) { return .key }
    if functionKeys.contains(Int(press.keyCode)) { return .key }
    // Arrows, Return, Tab, Escape and Delete come back as commands. They still have to be
    // offered, because the accent panel of a held key takes them without any text marked.
    return .text
  }

  enum Command: Equatable {
    /// Send the key press itself to Android.
    case key
    /// The editor's own Return action, such as search or send.
    case editorAction(Int)
    /// There is no key press to send, so press this Android key through the session.
    case androidKey(Int)
    case ignore
  }

  /// What to do with a command from the text system. `modifiers` are those of the key press
  /// that caused it, or nil for a command that came without one, as dictation's do.
  static func command(
    _ selector: Selector, modifiers: NSEvent.ModifierFlags?, editor: TextInputEditor
  ) -> Command {
    let isReturn = selector == #selector(NSResponder.insertNewline(_:))
    guard let modifiers else {
      if isReturn, let action = editor.returnAction { return .editorAction(action) }
      return androidKeys[selector].map(Command.androidKey) ?? .ignore
    }
    // Return with a modifier means something else to the app, such as a new line in a chat.
    if isReturn, modifiers.isDisjoint(with: [.shift, .option, .control, .command]),
      let action = editor.returnAction
    {
      return .editorAction(action)
    }
    return .key
  }

  private static let functionKeys: Set<Int> = [
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
    kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
  ]

  private static let androidKeys: [Selector: Int] = [
    #selector(NSResponder.insertNewline(_:)): AndroidText.enter,
    #selector(NSResponder.insertLineBreak(_:)): AndroidText.enter,
    #selector(NSResponder.insertTab(_:)): AndroidText.tab,
    #selector(NSResponder.deleteBackward(_:)): AndroidText.delete,
    #selector(NSResponder.deleteForward(_:)): AndroidText.forwardDelete,
    #selector(NSResponder.cancelOperation(_:)): AndroidText.escape,
    #selector(NSResponder.moveUp(_:)): AndroidText.up,
    #selector(NSResponder.moveDown(_:)): AndroidText.down,
    #selector(NSResponder.moveLeft(_:)): AndroidText.left,
    #selector(NSResponder.moveRight(_:)): AndroidText.right,
    #selector(NSResponder.moveToBeginningOfLine(_:)): AndroidText.lineStart,
    #selector(NSResponder.moveToEndOfLine(_:)): AndroidText.lineEnd,
    #selector(NSResponder.pageUp(_:)): AndroidText.pageUp,
    #selector(NSResponder.pageDown(_:)): AndroidText.pageDown,
  ]
}

/// Puts key presses and text operations in one order, and lets each go to Android only when
/// what came before it has been dealt with.
///
/// Text reaches Android through the guest service and keys through the engine's keyboard. The
/// two can overtake each other. So a key waits here until Android reports the text before it
/// as applied, and text waits behind a key that waits. Each operation leaves with the keys
/// that went since the operation before it. The guest holds the operation back until it has
/// seen those keys pass. `TextInputOrder.java` in the guest service is the other half.
///
/// Everything a window types goes through one of these. Nothing else may send a key that an app
/// can see to the engine, or an operation to the guest, or the order is lost. The one key that
/// goes around it is `EngineControl.wakeDisplay`. Android's window policy keeps that key, so
/// neither the app nor the guest's input method sees it pass.
struct KeyGate {
  struct Key: Equatable {
    var code: UInt16
    var isDown: Bool
  }

  enum Item: Equatable {
    case key(Key)
    /// `closes` marks the last operation of one change to the composer.
    case operation(TextOperation, closes: Bool)
  }

  /// Something that may go now.
  struct Release: Equatable {
    var item: Item
    /// For an operation: the keys that went since the last operation, oldest first. Each is
    /// the engine's key code, negative for a release.
    var keys: [Int] = []
    /// Older keys that `keys` leaves out.
    var skipped = 0
  }

  /// A key waits this long at most. The guest may have stopped answering.
  ///
  /// It has to outlast the guest's own waits, 100 ms for a key and 250 ms for an editor, and a
  /// busy app. The guest holds text until such an app answers, and a key let go before that
  /// overtakes the text. The app could not have acted on the key any sooner.
  static let patience = Duration.seconds(1)
  /// An operation names this many keys at most. `TextInputOrder.MAX_KEYS` is the guest's copy.
  static let maxKeys = 32
  /// Control, Shift, Option, Caps Lock and Meta, as the engine's key codes. They do not
  /// change what an operation types, so they wait for no text and are not named.
  /// `TextInputRules.isOrderedKey` is the guest's copy.
  static let modifiers: Set<UInt16> = [29, 97, 42, 54, 56, 100, 58, 125, 126]

  private var queue: [Item] = []
  /// The last operation sent, and the last one the guest reports as dealt with.
  private var lastSent: UInt64 = 0
  private var lastApplied: UInt64 = 0
  private var keys: [Int] = []
  private var skipped = 0

  /// Something waits. After `next` returned nil it is a key behind text.
  var isHolding: Bool { !queue.isEmpty }

  mutating func add(_ item: Item) {
    queue.append(item)
  }

  /// The oldest item if it may go now. Things leave in the order they came, so one waiting
  /// key holds up all that is behind it. Pass `namingKeys` while an Android editor has
  /// input. Only then does the guest see keys pass.
  mutating func next(namingKeys: Bool) -> Release? {
    guard let item = queue.first else { return nil }
    switch item {
    case .key(let key):
      let isModifier = Self.modifiers.contains(key.code)
      guard isModifier || lastSent <= lastApplied else { return nil }
      queue.removeFirst()
      if namingKeys && !isModifier {
        keys.append(key.isDown ? Int(key.code) : -Int(key.code))
        if keys.count > Self.maxKeys {
          keys.removeFirst()
          skipped += 1
        }
      }
      return Release(item: item)
    case .operation:
      queue.removeFirst()
      defer { forgetKeys() }
      return Release(item: item, keys: keys, skipped: skipped)
    }
  }

  /// The operation that `next` released went out with this number.
  mutating func sent(_ sequence: UInt64) {
    lastSent = max(lastSent, sequence)
  }

  mutating func applied(through sequence: UInt64) {
    lastApplied = max(lastApplied, sequence)
  }

  /// Stops waiting for the text sent so far. It may never be reported.
  mutating func giveUp() {
    lastApplied = max(lastApplied, lastSent)
  }

  /// The editor is gone, and with it the reason to name the keys that went so far.
  mutating func forgetKeys() {
    keys = []
    skipped = 0
  }
}
