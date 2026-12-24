import Carbon.HIToolbox

/// Holds macOS's secure event input for one view, while someone types a password into Android
/// through it. With it on, other Mac processes cannot watch the keys.
///
/// macOS counts the calls. Secure event input stays on until every call that turned it on has
/// been matched, and it then breaks the shortcuts of other apps. So this takes it at most
/// once, and gives it back whenever any one of the facts below stops holding, and when the
/// view goes away. macOS also gives it back if the app crashes.
final class SecureInput {
  /// Everything that has to hold. Typing a password needs all of it.
  struct Facts: Equatable {
    /// An Android password field has input on the view's display.
    var isPasswordEditor = false
    var isInputEnabled = false
    var isFirstResponder = false
    var isKeyWindow = false
    var isAppActive = false

    var wantsSecureInput: Bool {
      isPasswordEditor && isInputEnabled && isFirstResponder && isKeyWindow && isAppActive
    }
  }

  private let enable: () -> Bool
  private let disable: () -> Void
  private(set) var isOn = false

  /// `enable` says whether macOS turned it on. The defaults are the system calls.
  init(
    enable: @escaping () -> Bool = { EnableSecureEventInput() == noErr },
    disable: @escaping () -> Void = { _ = DisableSecureEventInput() }
  ) {
    self.enable = enable
    self.disable = disable
  }

  deinit {
    if isOn { disable() }
  }

  func update(_ facts: Facts) {
    set(facts.wantsSecureInput)
  }

  func set(_ wanted: Bool) {
    guard wanted != isOn else { return }
    if wanted {
      isOn = enable()
    } else {
      isOn = false
      disable()
    }
  }
}
