import EngineClient

/// A controller reports its whole state, even when only one stick moved.
/// A button held across a handover belongs to neither side until released.
@MainActor
final class GamepadRouting {
  private let redirect: (GamepadReport) -> Bool
  private let post: (GamepadReport) -> Void
  private var last: GamepadReport?
  private var held = GamepadReport()
  private var mappedTriggerRelease: Double?

  init(
    mappedTriggerRelease: Double?, redirect: @escaping (GamepadReport) -> Bool,
    post: @escaping (GamepadReport) -> Void
  ) {
    self.mappedTriggerRelease = mappedTriggerRelease
    self.redirect = redirect
    self.post = post
    // The engine keeps the last report of a process that was killed.
    send(GamepadReport())
  }

  func select(_ report: GamepadReport) {
    held = report
    send(report)
  }

  /// The old mapping has already lifted its fingers. Update Android now,
  /// even if the controller never sends another change.
  func reset(holding report: GamepadReport, mappedTriggerRelease: Double?) {
    // Switching a keyboard-only layout leaves Android's controller alone.
    guard self.mappedTriggerRelease != nil || mappedTriggerRelease != nil else { return }
    self.mappedTriggerRelease = mappedTriggerRelease
    // Android takes the current stick positions without replaying held presses.
    if mappedTriggerRelease == nil { return select(report) }
    held = report
    sendToGuest(GamepadReport())
  }

  func send(_ sample: GamepadReport) {
    var report = sample
    held.buttons.formIntersection(sample.buttons)
    report.buttons.subtract(held.buttons)
    if sample.hatX != held.hatX { held.hatX = 0 }
    if sample.hatY != held.hatY { held.hatY = 0 }
    if held.hatX != 0 { report.hatX = 0 }
    if held.hatY != 0 { report.hatY = 0 }
    if !pulled(sample.leftTrigger) { held.leftTrigger = 0 }
    if !pulled(sample.rightTrigger) { held.rightTrigger = 0 }
    if pulled(held.leftTrigger) { report.leftTrigger = 0 }
    if pulled(held.rightTrigger) { report.rightTrigger = 0 }
    // Ignore jitter smaller than one Android step during handover.
    // Exact center always releases a stick, even within the zero step.
    if mappedTriggerRelease != nil {
      if (held.leftX, held.leftY) != (0, 0), (sample.leftX, sample.leftY) != (0, 0),
        sample.encodedLeftStick == held.encodedLeftStick
      {
        (report.leftX, report.leftY) = (0, 0)
      } else {
        (held.leftX, held.leftY) = (0, 0)
      }
      if (held.rightX, held.rightY) != (0, 0), (sample.rightX, sample.rightY) != (0, 0),
        sample.encodedRightStick == held.encodedRightStick
      {
        (report.rightX, report.rightY) = (0, 0)
      } else {
        (held.rightX, held.rightY) = (0, 0)
      }
    }
    sendToGuest(redirect(report) ? GamepadReport() : report)
  }

  private func pulled(_ value: Float) -> Bool {
    if let mappedTriggerRelease { return Double(value) >= mappedTriggerRelease }
    // A trigger at rest can report a small value that rounds to zero on Android.
    return GamepadReport.encodedTrigger(value) != 0
  }

  private func sendToGuest(_ report: GamepadReport) {
    guard report != last else { return }
    last = report
    post(report)
  }
}
