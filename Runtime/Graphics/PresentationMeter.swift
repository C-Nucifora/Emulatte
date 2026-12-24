import QuartzCore
import Synchronization

/// Measures one display. Metal can record presentations while the UI samples.
public final class PresentationMeter: Sendable {
  private struct Window {
    let start: TimeInterval
    var previous: TimeInterval?
    var latest: TimeInterval?
    var times: Set<TimeInterval> = []
  }

  private let now: @Sendable () -> TimeInterval
  private let window: Mutex<Window>

  public convenience init() {
    self.init(now: { CACurrentMediaTime() })
  }

  /// Tests supply their own clock.
  init(now: @escaping @Sendable () -> TimeInterval) {
    self.now = now
    window = Mutex(Window(start: now()))
  }

  /// Records a drawable's host time in seconds. Callbacks can arrive out of
  /// order within a sample. Count each distinct presentation time once.
  public func record(_ presentedTime: TimeInterval) {
    guard presentedTime.isFinite, presentedTime > 0 else { return }
    window.withLock { current in
      if let previous = current.previous, presentedTime <= previous { return }
      current.times.insert(presentedTime)
      current.latest = max(current.latest ?? 0, presentedTime)
    }
  }

  /// Returns presentations per elapsed second since the last sample or init,
  /// and the nearest-rank 95th percentile of the gaps between presentations.
  /// Each gap belongs to the sample containing its second frame. An empty
  /// sample or a gap of at least one second breaks the sequence, so time
  /// spent idle doesn't count as a slow frame. No gaps means a nil percentile.
  public func sample() -> (fps: Double, p95Milliseconds: Double?) {
    let (batch, elapsed) = window.withLock { current in
      let next = Window(start: now(), previous: current.latest)
      defer { current = next }
      return (current, next.start - current.start)
    }
    guard !batch.times.isEmpty, elapsed > 0 else { return (0, nil) }
    let fps = Double(batch.times.count) / elapsed
    var previous = batch.previous
    var intervals: [TimeInterval] = []
    for time in batch.times.sorted() {
      if let previous, time - previous < 1 {
        intervals.append(time - previous)
      }
      previous = time
    }
    guard !intervals.isEmpty else { return (fps, nil) }
    intervals.sort()
    let rank = Int((Double(intervals.count) * 0.95).rounded(.up))
    return (fps, intervals[rank - 1] * 1_000)
  }
}
