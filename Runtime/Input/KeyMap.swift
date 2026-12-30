import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

/// Translates Mac key positions to Linux input event codes. The guest's own
/// keyboard layout decides which character a position types.
enum KeyMap {
  static let backspace: UInt16 = 14
  static let leftControl: UInt16 = 29
  static let leftOption: UInt16 = 56
  static let capsLock: UInt16 = 58
  static let home: UInt16 = 102
  static let end: UInt16 = 107
  static let back: UInt16 = 158

  /// The code for a key that is not a modifier, or nil if Linux has no match.
  static func code(for keyCode: UInt16) -> UInt16? {
    switch Int(keyCode) {
    // macOS swaps these two keys on ISO keyboards.
    case kVK_ISO_Section: isISOKeyboard ? grave : iso102
    case kVK_ANSI_Grave: isISOKeyboard ? iso102 : grave
    case let key: codes[key]
    }
  }

  /// The codes of the Shift, Control and Option keys that are down.
  static func modifiers(
    in flags: NSEvent.ModifierFlags, bothIfUnspecified: Bool = false
  ) -> Set<UInt16> {
    var down: Set<UInt16> = []
    for key in modifierKeys where flags.contains(key.flag) {
      let isRight = flags.rawValue & UInt(key.rightMask) != 0
      let isLeft = flags.rawValue & UInt(key.leftMask) != 0
      // Software events can omit the side. Start on the left, but keep
      // either side when checking for missed releases.
      if isLeft || !isRight { down.insert(key.left) }
      if isRight || (bothIfUnspecified && !isLeft) { down.insert(key.right) }
    }
    return down
  }

  /// Each event repeats the modifier flags, including presses that the game
  /// took. Leave the other side alone when both keys are down. If a synthetic
  /// event has no side bits, the shared flag can stand for either press.
  static func inputFlags(
    _ flags: NSEvent.ModifierFlags, excluding gameKeys: Set<UInt16>
  ) -> NSEvent.ModifierFlags {
    guard !gameKeys.isEmpty else { return flags }
    var raw = flags.rawValue
    for key in modifierKeys where flags.contains(key.flag) {
      let left = gameKeys.contains(UInt16(key.leftMac))
      let right = gameKeys.contains(UInt16(key.rightMac))
      guard left || right else { continue }
      if left { raw &= ~UInt(key.leftMask) }
      if right { raw &= ~UInt(key.rightMask) }
      if raw & UInt(key.leftMask | key.rightMask) == 0 { raw &= ~key.flag.rawValue }
    }
    return NSEvent.ModifierFlags(rawValue: raw)
  }

  /// Remove the game's modifiers when the key arrives. The press can reach
  /// the text system or Android after the player has let go of the game key.
  @MainActor
  static func keyPress(_ event: NSEvent, excluding gameKeys: Set<UInt16>) -> NSEvent? {
    guard !event.modifierFlags.contains(.command) else { return event }
    let flags = inputFlags(event.modifierFlags, excluding: gameKeys)
    guard flags != event.modifierFlags else { return event }
    guard let characters = event.characters(byApplyingModifiers: flags) else { return nil }
    return NSEvent.keyEvent(
      with: .keyDown, location: event.locationInWindow, modifierFlags: flags,
      timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
      characters: characters,
      charactersIgnoringModifiers: event.characters(byApplyingModifiers: flags.intersection(.shift))
        ?? characters,
      isARepeat: event.isARepeat, keyCode: event.keyCode)
  }

  /// The Android form of a Command shortcut, or nil to leave it to macOS.
  static func shortcut(for event: NSEvent) -> (code: UInt16, modifier: UInt16?)? {
    // Control and Option with Command belong to the system, such as full screen.
    guard event.modifierFlags.isDisjoint(with: [.control, .option]) else { return nil }
    switch Int(event.keyCode) {
    case kVK_LeftArrow: return (home, nil)
    case kVK_RightArrow: return (end, nil)
    case kVK_UpArrow: return (home, leftControl)
    case kVK_DownArrow: return (end, leftControl)
    // Android deletes the whole line, not only the part before the cursor.
    case kVK_Delete: return (backspace, leftOption)
    default:
      // Matched by letter, so Command-Q still quits on an AZERTY layout.
      guard let letter = event.characters(byApplyingModifiers: .command)?.lowercased(),
        let code = controlShortcuts[letter]
      else { return nil }
      return (code, leftControl)
    }
  }

  /// Letters whose Command shortcut becomes a Control shortcut in Android.
  /// H, M, N, O, Q and W are left out because they belong to Mac windows.
  // Convert the selected letter, regardless of the key's position on the Mac.
  static let controlShortcuts: [String: UInt16] = [
    "a": 30, "b": 48, "c": 46, "f": 33, "g": 34, "i": 23, "k": 37, "l": 38,
    "p": 25, "r": 19, "s": 31, "t": 20, "u": 22, "v": 47, "x": 45, "y": 21, "z": 44,
  ]

  /// AppKit reports Fn through a modifier change at this Mac key code.
  static let macFunctionKey = UInt16(kVK_Function)
  static let functionSources: Set<UInt16> = [backspace, 103, 105, 106, 108]
  static let functionRemaps: Set<UInt16> = [home, end, 104, 109, 111]
  static let wordEditing: Set<UInt16> = [backspace, 105, 106, 111]

  private static let grave: UInt16 = 41
  private static let iso102: UInt16 = 86

  private static var isISOKeyboard: Bool {
    Int(KBGetLayoutType(Int16(LMGetKbdType()))) == kKeyboardISO
  }

  private static let modifierKeys:
    [(
      flag: NSEvent.ModifierFlags, leftMask: Int32, rightMask: Int32, left: UInt16, right: UInt16,
      leftMac: Int, rightMac: Int
    )] = [
      (.shift, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK, 42, 54, kVK_Shift, kVK_RightShift),
      (
        .control, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK, leftControl, 97, kVK_Control,
        kVK_RightControl
      ),
      (
        .option, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK, leftOption, 100, kVK_Option,
        kVK_RightOption
      ),
    ]

  private static let codes: [Int: UInt16] = [
    kVK_Escape: 1,
    kVK_ANSI_1: 2, kVK_ANSI_2: 3, kVK_ANSI_3: 4, kVK_ANSI_4: 5, kVK_ANSI_5: 6,
    kVK_ANSI_6: 7, kVK_ANSI_7: 8, kVK_ANSI_8: 9, kVK_ANSI_9: 10, kVK_ANSI_0: 11,
    kVK_ANSI_Minus: 12, kVK_ANSI_Equal: 13, kVK_Delete: backspace, kVK_Tab: 15,
    kVK_ANSI_Q: 16, kVK_ANSI_W: 17, kVK_ANSI_E: 18, kVK_ANSI_R: 19, kVK_ANSI_T: 20,
    kVK_ANSI_Y: 21, kVK_ANSI_U: 22, kVK_ANSI_I: 23, kVK_ANSI_O: 24, kVK_ANSI_P: 25,
    kVK_ANSI_LeftBracket: 26, kVK_ANSI_RightBracket: 27, kVK_Return: 28,
    kVK_ANSI_A: 30, kVK_ANSI_S: 31, kVK_ANSI_D: 32, kVK_ANSI_F: 33, kVK_ANSI_G: 34,
    kVK_ANSI_H: 35, kVK_ANSI_J: 36, kVK_ANSI_K: 37, kVK_ANSI_L: 38,
    kVK_ANSI_Semicolon: 39, kVK_ANSI_Quote: 40, kVK_ANSI_Backslash: 43,
    kVK_ANSI_Z: 44, kVK_ANSI_X: 45, kVK_ANSI_C: 46, kVK_ANSI_V: 47, kVK_ANSI_B: 48,
    kVK_ANSI_N: 49, kVK_ANSI_M: 50,
    kVK_ANSI_Comma: 51, kVK_ANSI_Period: 52, kVK_ANSI_Slash: 53, kVK_Space: 57,

    kVK_F1: 59, kVK_F2: 60, kVK_F3: 61, kVK_F4: 62, kVK_F5: 63, kVK_F6: 64, kVK_F7: 65,
    kVK_F8: 66, kVK_F9: 67, kVK_F10: 68, kVK_F11: 87, kVK_F12: 88, kVK_F13: 183,
    kVK_F14: 184, kVK_F15: 185, kVK_F16: 186, kVK_F17: 187, kVK_F18: 188, kVK_F19: 189,
    kVK_F20: 190,

    kVK_Home: home, kVK_UpArrow: 103, kVK_PageUp: 104, kVK_LeftArrow: 105,
    kVK_RightArrow: 106, kVK_End: end, kVK_DownArrow: 108, kVK_PageDown: 109,
    kVK_Help: 110, kVK_ForwardDelete: 111, kVK_ContextualMenu: 127,

    kVK_ANSI_KeypadClear: 69, kVK_ANSI_KeypadMultiply: 55, kVK_ANSI_KeypadMinus: 74,
    kVK_ANSI_KeypadPlus: 78, kVK_ANSI_KeypadDecimal: 83, kVK_ANSI_KeypadEnter: 96,
    kVK_ANSI_KeypadDivide: 98, kVK_ANSI_KeypadEquals: 117,
    kVK_ANSI_Keypad7: 71, kVK_ANSI_Keypad8: 72, kVK_ANSI_Keypad9: 73,
    kVK_ANSI_Keypad4: 75, kVK_ANSI_Keypad5: 76, kVK_ANSI_Keypad6: 77,
    kVK_ANSI_Keypad1: 79, kVK_ANSI_Keypad2: 80, kVK_ANSI_Keypad3: 81,
    kVK_ANSI_Keypad0: 82,

    kVK_JIS_Underscore: 89, kVK_JIS_KeypadComma: 121, kVK_JIS_Kana: 122,
    kVK_JIS_Eisu: 123, kVK_JIS_Yen: 124,
  ]
}
