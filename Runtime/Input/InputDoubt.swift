/// Whether the Mac knows which Android editor has input.
///
/// A key, a click or an editor action can move input to another field. The guest reports the new
/// editor a moment later. Until then the next letter may belong to a password, and an input
/// method must not see it. So after each of these the Mac asks the guest whether input has
/// settled. The guest reports any new editor before it answers.
struct InputDoubt {
  /// Input may have moved since the guest last said that it had settled.
  private(set) var isOpen = false
  /// The answer took too long. Presses are then typed as into a password field.
  private(set) var isBlind = false
  /// Something that can move input went out after the newest question.
  private(set) var needsQuestion = false
  /// Questions on their way out, and the number of the last one that left.
  private var leaving = 0
  private var asked: UInt64?

  var isWaitingForAnswer: Bool { leaving > 0 || asked != nil }

  /// Keys that change text and stay in their field. Text behind them need not wait on the Mac,
  /// because the guest keeps it in order. Backspace and Forward Delete, as the engine's codes.
  private static let editingKeys: Set<UInt16> = [14, 111]

  static func canMoveInput(_ key: KeyGate.Key) -> Bool {
    !KeyGate.modifiers.contains(key.code) && !editingKeys.contains(key.code)
  }

  mutating func open() {
    isOpen = true
    needsQuestion = true
  }

  mutating func willAsk() {
    needsQuestion = false
    leaving += 1
  }

  /// The question left with this number, or with 0 because the guest is gone.
  mutating func ask(_ sequence: UInt64) {
    leaving -= 1
    if sequence != 0 { asked = sequence }
  }

  /// The guest has dealt with everything up to `sequence`. Returns true if that settles it.
  mutating func answered(through sequence: UInt64) -> Bool {
    guard leaving == 0, let asked, sequence >= asked else { return false }
    self.asked = nil
    guard !needsQuestion else { return false }
    isOpen = false
    isBlind = false
    return true
  }

  mutating func goBlind() {
    if isOpen { isBlind = true }
  }
}
