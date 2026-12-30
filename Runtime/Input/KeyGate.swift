import EngineClient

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

  /// Capture display coordinates before waiting for text. The Mac window can resize meanwhile.
  enum Touch: Equatable {
    case down(TouchContact)
    case move(TouchContact)
    case up
  }

  enum Item: Equatable {
    case key(Key)
    /// A click can move input. It waits for the text before it, which belongs to the old editor.
    case touch(Touch)
    /// `closes` marks the last operation of one change to the composer.
    case operation(TextOperation, closes: Bool)

    var isTouch: Bool {
      if case .touch = self { true } else { false }
    }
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
  /// Both sides use 32. The number is a guess.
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

  var hasTouches: Bool { queue.contains(where: \.isTouch) }

  mutating func discardTouches() { queue.removeAll(where: \.isTouch) }

  /// An edit waiting behind a key or click has no sequence number yet.
  func hasEdit(after sequence: UInt64) -> Bool {
    lastSent > sequence || queue.contains {
      if case .operation(_, closes: true) = $0 { return true }
      return false
    }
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
    case .touch:
      guard lastSent <= lastApplied else { return nil }
      queue.removeFirst()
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
