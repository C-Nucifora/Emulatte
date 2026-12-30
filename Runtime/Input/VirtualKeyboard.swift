/// Maps Mac key positions to Android KeyEvent codes for `vdm.key`.
/// Android's keyboard layout determines the text. This does no IME composition.
package enum VirtualKeyboard {
  /// AppKit reports these codes for Fn with the arrows or Delete on a compact keyboard.
  package static func navigationRemap(_ code: UInt16) -> Bool {
    navigationSources[code] != nil
  }

  // Home, End, Page Up, Page Down and Forward Delete back to their physical keys.
  static let navigationSources: [UInt16: UInt16] = [
    0x73: 0x7B, 0x77: 0x7C, 0x74: 0x7E, 0x79: 0x7D, 0x75: 0x33,
  ]

  /// Leave Command combinations and system shortcuts to AppKit before calling.
  /// Send each modifier as its own press and release.
  package static func androidKeyCode(for macKeyCode: UInt16) -> Int? {
    codes[macKeyCode]
  }

  // Mac kVK positions in hex, Android KEYCODE values in decimal. Only include
  // keys in AOSP's VirtualKeyboard::KEY_CODE_MAPPING in VirtualInputDevice.cpp.
  private static let codes: [UInt16: Int] = [
    // A through Z
    0x00: 29, 0x0B: 30, 0x08: 31, 0x02: 32, 0x0E: 33, 0x03: 34, 0x05: 35,
    0x04: 36, 0x22: 37, 0x26: 38, 0x28: 39, 0x25: 40, 0x2E: 41, 0x2D: 42,
    0x1F: 43, 0x23: 44, 0x0C: 45, 0x0F: 46, 0x01: 47, 0x11: 48, 0x20: 49,
    0x09: 50, 0x0D: 51, 0x07: 52, 0x10: 53, 0x06: 54,
    // 0 through 9
    0x1D: 7, 0x12: 8, 0x13: 9, 0x14: 10, 0x15: 11,
    0x17: 12, 0x16: 13, 0x1A: 14, 0x1C: 15, 0x19: 16,
    // Grave, minus, equals, brackets, backslash, semicolon, quote, comma, period, slash
    0x32: 68, 0x1B: 69, 0x18: 70, 0x21: 71, 0x1E: 72, 0x2A: 73,
    0x29: 74, 0x27: 75, 0x2B: 55, 0x2F: 56, 0x2C: 76,
    // JIS Yen, underscore (Ro), keypad comma, Eisu and Kana
    0x5D: 216, 0x5E: 217, 0x5F: 159, 0x66: 212, 0x68: 218,

    0x31: 62,  // Space
    0x24: AndroidText.enter, 0x30: AndroidText.tab, 0x35: AndroidText.escape,
    0x33: AndroidText.delete, 0x75: AndroidText.forwardDelete,
    0x72: 124,  // Help occupies the Insert position.
    0x73: AndroidText.lineStart, 0x77: AndroidText.lineEnd,
    0x74: AndroidText.pageUp, 0x79: AndroidText.pageDown,
    0x7B: AndroidText.left, 0x7C: AndroidText.right,
    0x7D: AndroidText.down, 0x7E: AndroidText.up,

    0x38: 59, 0x3C: 60,  // Shift
    0x3B: 113, 0x3E: 114,  // Control
    0x3A: 57, 0x3D: 58,  // Option maps to Alt.
    0x39: 115,  // Caps Lock
    // F1 through F13
    0x7A: 131, 0x78: 132, 0x63: 133, 0x76: 134, 0x60: 135, 0x61: 136,
    0x62: 137, 0x64: 138, 0x65: 139, 0x6D: 140, 0x67: 141, 0x6F: 142, 0x69: 326,

    0x47: 143,  // Keypad Clear occupies the Num Lock position.
    // Keypad 0 through 9
    0x52: 144, 0x53: 145, 0x54: 146, 0x55: 147, 0x56: 148,
    0x57: 149, 0x58: 150, 0x59: 151, 0x5B: 152, 0x5C: 153,
    // Divide, multiply, subtract, add, decimal, Enter, equals
    0x4B: 154, 0x43: 155, 0x4E: 156, 0x45: 157, 0x41: 158, 0x4C: 160, 0x51: 161,
  ]
}
