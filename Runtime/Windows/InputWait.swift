/// A displayed picture can outlive its touch coordinates. Count only the
/// visible part of that gap, even if the window spent minutes on another Space.
package struct InputWait {
  /// About seven frames at 60 Hz, like the window's resize settling interval.
  package static let delay = Duration.milliseconds(120)
  package private(set) var deadline: ContinuousClock.Instant?

  package init() {}

  /// Keep one deadline across an uncover followed by one or more new layouts.
  package mutating func update(
    visible: Bool, hasPicture: Bool, inputReady: Bool, now: ContinuousClock.Instant
  ) -> Bool {
    guard visible, hasPicture, !inputReady else {
      deadline = nil
      return false
    }
    if let deadline { return now >= deadline }
    deadline = now + Self.delay
    return false
  }
}
