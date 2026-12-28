/// A displayed picture can outlive its touch coordinates. Count only the
/// visible part of that gap, even if the window spent minutes on another Space.
package struct InputWait {
  package enum Reason: String, CaseIterable {
    case editor, uncover, space, resize
  }

  /// Leave short changes of layout silent, including ordinary resizes.
  /// The 500 ms is a guess.
  package static let delay = Duration.milliseconds(500)
  package var hiddenReason: Reason = .uncover
  package private(set) var reason: Reason?
  private var announced = false
  private var rejectedClick = false
  private var awaitingVisibility = false
  package private(set) var showing = false
  package private(set) var announce = false
  private var start: ContinuousClock.Instant?
  package var deadline: ContinuousClock.Instant? { start.map { $0 + Self.delay } }

  package init() {}

  package var message: String? {
    guard showing else { return nil }
    return rejectedClick
      ? "Waiting for Android…\nClick again when the window is ready."
      : "Waiting for Android…"
  }

  package func announcement(for title: String) -> String? {
    guard announce else { return nil }
    return rejectedClick
      ? "Your click in \(title) was ignored. Click again when Android is ready."
      : "Waiting for Android. Clicks in \(title) are ignored until it's ready."
  }

  /// Layouts arriving during a wait must not replace its reason or restart it.
  /// Report only gaps that ended with a usable picture.
  @discardableResult
  package mutating func update(
    visible: Bool, active: Bool, inputReady: Bool, cause: Reason, key: Bool = true,
    clicked: Bool = false, now: ContinuousClock.Instant
  ) -> (reason: Reason, duration: Duration, showedMessage: Bool, rejectedClick: Bool)? {
    announce = false
    // A primary click inside the picture can reach the key window before
    // AppKit reports that the covering window has gone away. Keep that
    // wait through any layout or focus updates before the notification.
    guard visible || clicked || awaitingVisibility, active, !inputReady else {
      defer {
        start = nil
        reason = nil
        showing = false
        announced = false
        rejectedClick = false
        awaitingVisibility = false
      }
      if visible, active, inputReady, let start, let reason { return (reason, now - start, showing, rejectedClick) }
      return nil
    }
    awaitingVisibility = !visible
    if start == nil {
      start = now
      // The click callback defaults to resize even when the window was covered.
      reason = !visible && cause == .resize ? hiddenReason : cause
    }
    if clicked { rejectedClick = true }
    if let deadline { showing = rejectedClick || now >= deadline }
    announce = showing && key && !announced
    if announce { announced = true }
    return nil
  }
}
