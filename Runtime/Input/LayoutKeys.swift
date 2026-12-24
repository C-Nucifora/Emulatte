import AppKit
import Carbon.HIToolbox

/// Turns key presses into the characters of the Mac's keyboard layout, without macOS's text
/// input system.
///
/// `InputView` types into an Android password field this way. The text input system brings
/// input methods, dictation and the emoji picker with it, and none of them may see a
/// password. A keyboard layout is only a table, so every layout types here, also Cyrillic or
/// Greek ones, and dead keys work. While an input method is selected, the layout under it
/// types.
struct LayoutKeys {
  enum Typed: Equatable {
    case text(String)
    /// A dead key, which types together with the next press, or the Delete that takes it back.
    case pending
    /// The press types nothing. It is a key such as an arrow, Return or Delete.
    case none
  }

  /// The table of one keyboard layout.
  struct Layout {
    /// A `UCKeyboardLayout`.
    let table: Data

    /// The layout in use now. With an input method selected, the one it types through.
    /// macOS answers questions about input sources on the main thread only.
    @MainActor static var current: Layout? {
      guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
        return nil
      }
      return Layout(source)
    }

    /// An installed layout by its input source ID, such as `com.apple.keylayout.US`. It need
    /// not be switched on in System Settings.
    @MainActor static func named(_ identifier: String) -> Layout? {
      let filter = [kTISPropertyInputSourceID as String: identifier] as CFDictionary
      guard let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue(),
        CFArrayGetCount(sources) > 0, let first = CFArrayGetValueAtIndex(sources, 0)
      else { return nil }
      return Layout(Unmanaged<TISInputSource>.fromOpaque(first).takeUnretainedValue())
    }

    /// Nil for the few old layouts that have no Unicode table.
    @MainActor private init?(_ source: TISInputSource) {
      guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
      else { return nil }
      table = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    }

    init(table: Data) { self.table = table }
  }

  /// The most that `UCKeyTranslate` can return. It refuses a key that types more than fits.
  private static let maxUnits = 255

  /// What the layout remembers between a dead key and the press after it.
  private var deadKeys: UInt32 = 0

  /// What a press of the key types. Only Shift, Option and Caps Lock change that.
  mutating func type(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, layout: Layout?)
    -> Typed
  {
    guard let layout else { return .none }
    if deadKeys != 0, Int(keyCode) == kVK_Delete {
      // Android has nothing of the dead key yet. The key would delete the letter before it.
      deadKeys = 0
      return .pending
    }
    var state = 0
    if modifiers.contains(.shift) { state |= shiftKey }
    if modifiers.contains(.option) { state |= optionKey }
    if modifiers.contains(.capsLock) { state |= alphaLock }
    var dead = deadKeys
    var units = [UniChar](repeating: 0, count: Self.maxUnits)
    var count = 0
    let status = layout.table.withUnsafeBytes { bytes -> OSStatus in
      guard let table = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self)
      else { return OSStatus(paramErr) }
      return UCKeyTranslate(
        table, keyCode, UInt16(kUCKeyActionDown), UInt32((state >> 8) & 0xFF),
        UInt32(LMGetKbdType()), 0, &dead, units.count, &count, &units)
    }
    guard status == noErr else {
      deadKeys = 0
      return .none
    }
    deadKeys = dead
    guard count > 0 else { return dead == 0 ? .none : .pending }
    let text = String(utf16CodeUnits: units, count: count)
    // Control codes, and AppKit's private codes for keys such as arrows, are keys.
    let isText = text.unicodeScalars.allSatisfy {
      $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value)
    }
    return isText ? .text(text) : .none
  }

  /// Forgets a dead key that was waiting for the next press.
  mutating func reset() {
    deadKeys = 0
  }
}
