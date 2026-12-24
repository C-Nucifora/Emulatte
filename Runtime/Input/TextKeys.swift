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

/// Holds key presses back until Android has dealt with the text typed before them.
///
/// Text reaches Android through the guest service and keys through the engine's keyboard. The
/// two can overtake each other. That matters most when one key press does both: with a Korean
/// syllable open, Return first commits the syllable and then has to act as Return.
struct KeyGate {
  struct Key: Equatable {
    var code: UInt16
    var isDown: Bool
  }

  /// A key waits this long at most. The session may have died with the text.
  static let patience = Duration.milliseconds(150)

  private var held: [(key: Key, after: UInt64)] = []
  /// The last operation sent, and the last one the guest reports as dealt with.
  private var lastSent: UInt64 = 0
  private var lastApplied: UInt64 = 0

  var isHolding: Bool { !held.isEmpty }

  mutating func sent(_ sequence: UInt64) {
    lastSent = max(lastSent, sequence)
  }

  /// True if the key may go to the engine now. Otherwise the gate keeps it. Keys leave in the
  /// order they came, so one waiting key holds up those behind it.
  mutating func admit(_ key: Key) -> Bool {
    guard !held.isEmpty || lastSent > lastApplied else { return true }
    held.append((key, lastSent))
    return false
  }

  /// Returns the keys that may go now, in order.
  mutating func applied(through sequence: UInt64) -> [Key] {
    lastApplied = max(lastApplied, sequence)
    let count = held.prefix { $0.after <= lastApplied }.count
    defer { held.removeFirst(count) }
    return held.prefix(count).map(\.key)
  }

  /// Gives up waiting. Returns every held key and stops holding for the text sent so far.
  mutating func releaseAll() -> [Key] {
    lastApplied = max(lastApplied, lastSent)
    defer { held = [] }
    return held.map(\.key)
  }
}
