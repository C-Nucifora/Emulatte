import AppKit
import EngineClient
import FrameDisplay
import PlayerWindows
import QuartzCore

/// The line under one window's title. It shows a recording that runs and, if
/// asked for, two frame rates: the frames the window showed each second and
/// the frames the engine published for its display.
///
/// A visible window with the rates on asks for the engine's counters once a
/// second. Covering the window or pausing Android stops both measurements.
@MainActor
final class WindowStatus {
  /// How often the line is written, and how often the engine is asked.
  private static let interval = Duration.seconds(1)

  private let window: NSWindow
  private let frames: FrameDisplayView
  private let control: EngineControl
  private let display: Int
  private let defaults = UserDefaults.standard
  private var meter: PresentationMeter?
  /// The meter was just started, so its first sample would cover no time.
  private var isMeasuring = false
  private var published = PublishedRate()
  private var lastRate: Double?
  private var statsFailure = false
  private var task: Task<Void, Never>?
  private var isStopped = false

  /// When a recording started, on the `CACurrentMediaTime` clock, or nil.
  var recordingSince: TimeInterval? {
    didSet { if recordingSince != oldValue { sync() } }
  }
  /// The engine lists `stats`. Without it only the window's own rate shows.
  var engineHasStats = false
  var isVisible = false {
    didSet { if isVisible != oldValue { sync() } }
  }
  var isPaused = false {
    didSet { if isPaused != oldValue { sync() } }
  }
  private(set) var showsRates = false

  /// `control` is the window's own connection and `display` its engine display.
  init(window: NSWindow, frames: FrameDisplayView, control: EngineControl, display: Int) {
    self.window = window
    self.frames = frames
    self.control = control
    self.display = display
  }

  /// Switches the rates on if they were on when this app last ran.
  func restore() {
    guard !isStopped, !showsRates, defaults.bool(forKey: WindowStateKeys.showsFrameRates) else {
      return
    }
    showsRates = true
    sync()
  }

  func toggleRates() {
    guard !isStopped else { return }
    showsRates.toggle()
    defaults.set(showsRates, forKey: WindowStateKeys.showsFrameRates)
    sync()
  }

  /// The window is closing.
  func stop() {
    isStopped = true
    showsRates = false
    recordingSince = nil
    sync()
  }

  /// Starts and stops the meter and the once-a-second writer to match what
  /// there is to show.
  private func sync() {
    let schedule = ReadoutSchedule(
      visible: isVisible, paused: isPaused, showsRates: showsRates, recording: recordingSince != nil
    )
    if schedule.measuresRates, meter == nil {
      let meter = PresentationMeter()
      frames.onPresentation = { meter.record($0) }
      self.meter = meter
      isMeasuring = true
      published.reset()
    } else if !schedule.measuresRates, meter != nil {
      frames.onPresentation = nil
      meter = nil
      published.reset()
    }
    task?.cancel()
    task = nil
    lastRate = nil
    statsFailure = false
    guard schedule.ticks else {
      if window.subtitle != schedule.idleText { window.subtitle = schedule.idleText }
      return
    }
    task = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        await self.write()
        do { try await Task.sleep(for: Self.interval) } catch { return }
      }
    }
  }

  private func write() async {
    var line = WindowReadout()
    if let meter {
      if isMeasuring {
        isMeasuring = false
        line.isMeasuring = true
      } else {
        let sample = meter.sample()
        line.presented = sample.fps
        line.p95Milliseconds = sample.p95Milliseconds
      }
      line.published = await publishedRate()
    }
    // The answer can arrive after the line was switched off or replaced.
    guard !Task.isCancelled else { return }
    line.recordingSeconds = recordingSince.map { CACurrentMediaTime() - $0 }
    let text = statsFailure ? line.text + "  " + EngineError.replyTooLarge.localizedDescription : line.text
    if window.subtitle != text { window.subtitle = text }
  }

  /// One `stats` query, for a window that can be seen. An engine that refuses
  /// the command is not asked again.
  private func publishedRate() async -> Double? {
    guard engineHasStats else {
      published.reset()
      return nil
    }
    do {
      let stats = try await control.stats()
      // A previous task can finish after the window has already resumed.
      // Its count must not seed the fresh meter.
      guard !Task.isCancelled, engineHasStats else { return nil }
      statsFailure = false
      guard let count = stats.displays[display]?.published else {
        published.reset()
        return nil
      }
      lastRate = published.rate(count: count, at: CACurrentMediaTime())
      return lastRate
    } catch EngineError.replyTooLarge {
      guard !Task.isCancelled else { return nil }
      statsFailure = true
      return lastRate
    } catch EngineError.rejected {
      guard !Task.isCancelled else { return nil }
      engineHasStats = false
    } catch {
      guard !Task.isCancelled else { return nil }
      // A closed connection ends the window, and a malformed answer may be a passing one.
    }
    published.reset()
    return nil
  }
}
