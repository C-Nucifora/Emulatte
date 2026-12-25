import Foundation

/// The line under a window's title: a recording that runs and, if asked for,
/// the frame rate.
package struct WindowReadout: Equatable, Sendable {
  /// Seconds since the recording started, or nil when none runs.
  package var recordingSeconds: Double?
  /// The frame rate is asked for and has no sample yet.
  package var isMeasuring = false
  /// Frames a second that reached the screen, as the window saw them.
  package var presented: Double?
  /// The 95th percentile of the time between two of them, in milliseconds.
  package var p95Milliseconds: Double?

  package init() {}

  /// Empty when there is nothing to say.
  package var text: String {
    var parts: [String] = []
    if let recordingSeconds { parts.append("Recording \(Self.clock(recordingSeconds))") }
    if let presented {
      parts.append(String(format: "%.0f fps", presented))
      if let p95Milliseconds { parts.append(String(format: "%.1f ms p95", p95Milliseconds)) }
    } else if isMeasuring {
      parts.append("Measuring frame rate…")
    }
    return parts.joined(separator: " · ")
  }

  /// Whole seconds as 0:07, 12:34 or 1:02:03.
  static func clock(_ seconds: Double) -> String {
    let total = seconds > 0 && seconds < 1e9 ? Int(seconds) : 0
    let minutes = total / 60 % 60
    let rest = total % 60
    return total >= 3600
      ? String(format: "%d:%02d:%02d", total / 3600, minutes, rest)
      : String(format: "%d:%02d", minutes, rest)
  }
}
