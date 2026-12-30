/// Who is offered a key first in a window that can both play and type.
///
/// 1. The game controls, when the mapping is on and the profile binds the key.
/// 2. The Mac's text input, when an Android text editor has input on the window.
/// 3. The engine's keyboard, as a raw key.
///
/// The keyboard belongs to typing while an Android text editor has input. The
/// controls only take a new press to stop a macro or release the pointer.
/// A person can write in a game's chat box without switching the mapping off.
/// Keys play again as soon as the editor loses input. A few events still
/// reach the controls while typing so nothing stays held or types by accident.
///
/// - the key above Tab to stop a macro, even during composition;
/// - every key release;
/// - a repeat of a key whose press the controls used before the editor took input.
///   A new press of that key means that its release was missed, so it types;
/// - a press with Command, which the controls never use but which lifts what they hold;
/// - Esc while mouse-look holds the pointer and no composition is open, which frees it.
///
/// This type only decides whether the controls see a key. A key they do not
/// use goes on to `InputView`, which alone decides between text and a raw key
/// and keeps those two in order. The controls send touches and never a key.
///
/// The mouse, the trackpad and a controller are not part of this. They keep
/// driving the controls while the person types.
public struct KeyOrder: Equatable, Sendable {
  /// What the window's text input is doing.
  public enum Typing: Equatable, Sendable {
    /// No Android text editor has input on the window. Keys can play.
    case off
    /// An Android text editor has input.
    case editing
    /// The Mac's input method also has text open.
    case composing

    /// From what the window's `InputView` reports: `isTypingText` and `isComposingText`.
    /// Nothing else decides, so a field without an input context, as a password field
    /// is, counts like any other.
    public init(isTypingText: Bool, isComposing: Bool) {
      self = !isTypingText ? .off : isComposing ? .composing : .editing
    }
  }

  public static let escapeKey: UInt16 = 53

  /// Keys whose press the controls used, until their release.
  public private(set) var usedKeys: Set<UInt16> = []

  public init() {}

  /// Whether the controls see the event before typing does.
  public func offersToControls(
    _ event: ControlsKeyEvent, typing: Typing, isPointerCaptured: Bool
  ) -> Bool {
    if !event.isDown || typing == .off { return true }
    if event.hasCommand || (event.isRepeat && usedKeys.contains(event.code)) { return true }
    // In a composition Esc cancels the open text, so it stays with the input method.
    return typing == .editing && event.code == Self.escapeKey && isPointerCaptured
  }

  /// Offers the event to the session if the rule allows it. True means the
  /// controls used it, and the window must not type it or send it as a key.
  @MainActor
  public mutating func route(
    _ event: ControlsKeyEvent, to session: ControlsSession, typing: Typing
  ) -> Bool {
    let stopsMacro =
      event.code == session.toggleKey && event.isDown && !event.isRepeat && !event.hasCommand
      && session.isPlayingMacro
    guard stopsMacro
      || offersToControls(event, typing: typing, isPointerCaptured: session.isPointerCaptured)
    else {
      if usedKeys.remove(event.code) != nil {
        // The press the controls had is over, although nobody saw it end.
        var release = event
        release.isDown = false
        _ = session.handle(release)
      }
      return false
    }
    var used = session.handle(event)
    if event.isRepeat && !event.hasCommand && usedKeys.contains(event.code) {
      // The mapping went off or changed under a held key. Its repeats must not
      // start to type or reach Android as a key.
      used = true
    }
    if !event.isDown {
      usedKeys.remove(event.code)
    } else if used {
      usedKeys.insert(event.code)
    }
    return used
  }

  /// The held keys whose release nobody delivered, for the window to lift.
  /// `isDown` asks macOS. While secure event input is on macOS may keep the
  /// state of the keyboard to itself, so the answer waits until it is off.
  public static func missedReleases(
    of held: Set<UInt16>, isSecureInputOn: Bool, isDown: (UInt16) -> Bool
  ) -> [UInt16] {
    isSecureInputOn ? [] : held.sorted().filter { !isDown($0) }
  }

  /// Release the keys from one poll together. Recalculating between releases
  /// can make a joystick turn or a turbo button tap once more.
  @MainActor
  public mutating func releaseMissedKeys(
    _ codes: [UInt16], in session: ControlsSession, at time: Double
  ) {
    guard !codes.isEmpty else { return }
    usedKeys.subtract(codes)
    session.releaseKeys(codes, at: time)
  }

  /// The window lost the keyboard and the session let go of everything.
  public mutating func reset() { usedKeys = [] }
}
