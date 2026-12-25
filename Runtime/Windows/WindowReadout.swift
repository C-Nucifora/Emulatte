import Foundation

/// A covered recording holds the last picture. Explain it once, then leave the
/// title alone until the window returns.
package struct ReadoutSchedule: Equatable, Sendable {
  package let measuresRates: Bool
  package let ticks: Bool
  package let idleText: String

  package init(visible: Bool, paused: Bool, showsRates: Bool, recording: Bool) {
    measuresRates = visible && !paused && showsRates
    ticks = visible && !paused && (showsRates || recording)
    if recording && !visible {
      idleText = "Recording waiting for the window to be visible"
    } else if recording && paused {
      idleText = "Recording paused"
    } else {
      idleText = ""
    }
  }
}

/// The line under a window's title: a recording that runs and, if asked for,
/// the frame rates.
///
/// Two rates stand side by side so that a gap between them shows. `shown` is
/// what reached the screen and `published` is what the engine made. An app that
/// draws 60 frames while the window shows 30 is being held back on the Mac.
package struct WindowReadout: Equatable, Sendable {
  /// Seconds since the recording started, or nil when none runs.
  package var recordingSeconds: Double?
  /// The frame rate is asked for and has no sample yet.
  package var isMeasuring = false
  /// Frames a second that reached the screen, as the window saw them.
  package var presented: Double?
  /// The 95th percentile of the time between two of them, in milliseconds.
  package var p95Milliseconds: Double?
  /// Frames a second the engine published for the display. Nil when the engine
  /// was not asked or could not say.
  package var published: Double?

  package init() {}

  /// Empty when there is nothing to say.
  package var text: String {
    var parts: [String] = []
    if let recordingSeconds { parts.append("Recording \(Self.clock(recordingSeconds))") }
    if let presented {
      parts.append(String(format: "%.0f fps shown", presented))
      if let published { parts.append(String(format: "%.0f published", published)) }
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

/// Turns the engine's count of frames published since it started into frames
/// a second, from one reading to the next.
package struct PublishedRate: Sendable {
  private var last: (count: UInt64, time: Double)?

  package init() {}

  /// The rate since the reading before this one. Nil for the first reading, for
  /// one that is not later than the last, and after the count went down, which
  /// means the engine started again.
  package mutating func rate(count: UInt64, at time: Double) -> Double? {
    let previous = last
    last = (count, time)
    guard let previous, time > previous.time, count >= previous.count else { return nil }
    return Double(count - previous.count) / (time - previous.time)
  }

  /// The next reading starts afresh, as after a stretch without readings.
  package mutating func reset() { last = nil }
}
