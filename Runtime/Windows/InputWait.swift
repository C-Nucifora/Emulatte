/// A displayed picture can outlive its touch coordinates. Count only the
/// visible part of that gap, even if the window spent minutes on another Space.
package struct InputWait {
  package enum Reason: String, CaseIterable {
    case editor, uncover, space, resize
  }

  /// Leave short changes of layout silent, including ordinary resizes.
  /// The 500 ms is a guess.
  package static let delay = Duration.milliseconds(500)
  package private(set) var reason: Reason?
  private var announced = false
  private var rejectedClick = false
  package private(set) var showing = false
  package private(set) var announce = false
  private var start: ContinuousClock.Instant?
  package var deadline: ContinuousClock.Instant? { start.map { $0 + Self.delay } }

  package init() {}

  /// Layouts arriving during a wait must not replace its reason or restart it.
  /// Report only gaps that ended with a usable picture.
  @discardableResult
  package mutating func update(
    visible: Bool, active: Bool, inputReady: Bool, cause: Reason, key: Bool = true,
    clicked: Bool = false, now: ContinuousClock.Instant
  ) -> (reason: Reason, duration: Duration, showedMessage: Bool, rejectedClick: Bool)? {
    announce = false
    // A primary click inside the picture can reach the key window before
    // AppKit reports that the covering window has gone away.
    guard visible || clicked, active, !inputReady else {
      defer {
        start = nil
        reason = nil
        showing = false
        announced = false
        rejectedClick = false
      }
      if visible, active, inputReady, let start, let reason { return (reason, now - start, showing, rejectedClick) }
      return nil
    }
    if start == nil {
      start = now
      reason = cause
    }
    if clicked { rejectedClick = true }
    if let deadline { showing = rejectedClick || now >= deadline }
    announce = showing && key && !announced
    if announce { announced = true }
    return nil
  }
}
