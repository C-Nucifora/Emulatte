import AppKit
import EngineClient
import FrameDisplay
import PlayerWindows
import QuartzCore

/// The line under one window's title. It shows a recording that runs and, if
/// asked for, two frame rates: the frames the window showed each second and
/// the frames the engine published for its display.
///
/// Nothing runs while there is nothing to show. Otherwise the line is written
/// once a second. With the rates on, a window that can be seen also asks the
/// engine for its counters once a second. A hidden one asks nothing.
@MainActor
final class WindowStatus {
  /// How often the line is written, and how often the engine is asked.
  private static let interval = Duration.seconds(1)
  /// Whether the rates are on. Each launcher has its own defaults, so the
  /// choice is remembered for each app. Off until someone switches it on.
  private static let ratesKey = "showsFrameRates"

  private let window: NSWindow
  private let frames: FrameDisplayView
  private let control: EngineControl
  private let display: Int
  private let defaults = UserDefaults.standard
  private var meter: PresentationMeter?
  /// The meter was just started, so its first sample would cover no time.
  private var isMeasuring = false
  private var published = PublishedRate()
  private var task: Task<Void, Never>?
  private var isStopped = false

  /// When a recording started, on the `CACurrentMediaTime` clock, or nil.
  var recordingSince: TimeInterval? {
    didSet { if recordingSince != oldValue { sync() } }
  }
  /// The engine lists `stats`. Without it only the window's own rate shows.
  var engineHasStats = false
  /// Whether the window can be seen. Tells when to leave the engine alone.
  var isVisible: () -> Bool = { true }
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
    guard !isStopped, !showsRates, defaults.bool(forKey: Self.ratesKey) else { return }
    showsRates = true
    sync()
  }

  func toggleRates() {
    guard !isStopped else { return }
    showsRates.toggle()
    defaults.set(showsRates, forKey: Self.ratesKey)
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
    if showsRates, meter == nil {
      let meter = PresentationMeter()
      frames.onPresentation = { meter.record($0) }
      self.meter = meter
      isMeasuring = true
      published.reset()
    } else if !showsRates, meter != nil {
      frames.onPresentation = nil
      meter = nil
    }
    task?.cancel()
    task = nil
    guard showsRates || recordingSince != nil else {
      window.subtitle = ""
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
    window.subtitle = line.text
  }

  /// One `stats` query, for a window that can be seen. An engine that refuses
  /// the command is not asked again.
  private func publishedRate() async -> Double? {
    guard engineHasStats, isVisible() else {
      published.reset()
      return nil
    }
    do {
      let stats = try await control.stats()
      guard let count = stats.displays[display]?.published else { return nil }
      return published.rate(count: count, at: CACurrentMediaTime())
    } catch EngineError.rejected {
      engineHasStats = false
    } catch {
      // A closed connection ends the window, and a malformed answer may be a passing one.
    }
    published.reset()
    return nil
  }
}
