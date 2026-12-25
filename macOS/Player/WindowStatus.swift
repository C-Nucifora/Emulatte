import AppKit
import FrameDisplay
import PlayerWindows
import QuartzCore

/// The line under one window's title. It shows a recording that runs and, if
/// asked for, the frame rate.
///
/// Nothing runs while there is nothing to show. Otherwise the line is written
/// once a second.
@MainActor
final class WindowStatus {
  private static let interval = Duration.seconds(1)

  private let window: NSWindow
  private let frames: FrameDisplayView
  private var meter: PresentationMeter?
  /// The meter was just started, so its first sample would cover no time.
  private var isMeasuring = false
  private var task: Task<Void, Never>?
  private var isStopped = false

  /// When a recording started, on the `CACurrentMediaTime` clock, or nil.
  var recordingSince: TimeInterval? {
    didSet { if recordingSince != oldValue { sync() } }
  }
  private(set) var showsRates = false

  init(window: NSWindow, frames: FrameDisplayView) {
    self.window = window
    self.frames = frames
  }

  func toggleRates() {
    guard !isStopped else { return }
    showsRates.toggle()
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
        self.write()
        do { try await Task.sleep(for: Self.interval) } catch { return }
      }
    }
  }

  private func write() {
    var line = WindowReadout()
    line.recordingSeconds = recordingSince.map { CACurrentMediaTime() - $0 }
    if let meter {
      if isMeasuring {
        isMeasuring = false
        line.isMeasuring = true
      } else {
        let sample = meter.sample()
        line.presented = sample.fps
        line.p95Milliseconds = sample.p95Milliseconds
      }
    }
    window.subtitle = line.text
  }
}
