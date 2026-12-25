/// One per virtual window. Only the view that saw a press can release it.
package struct VirtualKeyPresses {
  package enum Event {
    case keyDown(isRepeat: Bool)
    case keyUp
    /// Supply the physical state of the side that changed, or the lock state for Caps Lock.
    case flagsChanged(isDown: Bool)
  }

  package enum Key: Equatable {
    case down(Int)
    case up(Int)
  }

  private var held: Set<Int> = []
  private var capsLock: Bool?

  package init() {}

  /// The host releases guest input on focus or placement loss and resize.
  package mutating func reset() {
    self = Self()
  }

  /// Pass the physical Fn state. Navigation keys can set the Function flag themselves.
  package mutating func handle(
    _ event: Event, keyCode: UInt16, command: Bool, function: Bool
  ) -> [Key] {
    // AppKit can swallow key ups during a shortcut. Finish earlier presses now.
    if command || (function && !VirtualKeyboard.navigationRemap(keyCode)) {
      defer { held.removeAll() }
      return held.sorted().map(Key.up)
    }
    guard let code = VirtualKeyboard.androidKeyCode(for: keyCode) else { return [] }
    let modifier = (0x38...0x3E).contains(keyCode)  // Shift, Caps Lock, Option and Control
    let down: Bool
    switch event {
    case .keyDown(let isRepeat):
      // Android repeats held keys itself.
      guard !modifier, !isRepeat else { return [] }
      down = true
    case .keyUp:
      guard !modifier else { return [] }
      down = false
    case .flagsChanged(let isDown):
      guard modifier else { return [] }
      if keyCode == 0x39 {
        // Each lock change is one tap in Android.
        guard capsLock != isDown else { return [] }
        capsLock = isDown
        return [.down(code), .up(code)]
      }
      down = isDown
    }
    if down { return held.insert(code).inserted ? [.down(code)] : [] }
    return held.remove(code) != nil ? [.up(code)] : []
  }
}
