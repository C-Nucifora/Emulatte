/// A displayed picture can outlive its touch coordinates. Count only the
/// visible part of that gap, even if the window spent minutes on another Space.
package struct InputWait {
  package enum Reason: String, CaseIterable {
    case editor, uncover, space, resize
  }

  /// About seven frames at 60 Hz, like the window's resize settling interval.
  package static let delay = Duration.milliseconds(120)
  package private(set) var reason: Reason?
  package private(set) var enabled = false
  package private(set) var showing = false
  package private(set) var announce = false
  private var start: ContinuousClock.Instant?
  package var deadline: ContinuousClock.Instant? { start.map { $0 + Self.delay } }

  package init() {}

  /// Layouts arriving during a wait must not replace its reason or restart it.
  /// Report only gaps that ended with a usable picture.
  @discardableResult
  package mutating func update(
    visible: Bool, active: Bool, inputReady: Bool, cause: Reason, now: ContinuousClock.Instant
  ) -> (reason: Reason, duration: Duration)? {
    enabled = active && inputReady
    announce = false
    guard visible, active, !inputReady else {
      defer {
        start = nil
        reason = nil
        showing = false
      }
      if visible, enabled, let start, let reason { return (reason, now - start) }
      return nil
    }
    if start == nil {
      start = now
      reason = cause
    }
    if !showing, let deadline, now >= deadline {
      showing = true
      announce = true
    }
    return nil
  }
}
