import Synchronization

/// The work on launchers after the app opens. It is due once, and may be stopped
/// for a removal of all data and started again if that doesn't happen.
@MainActor
public final class LauncherUpkeep {
  /// Whether one run of the work may still do something.
  public final class Permit: Sendable {
    private let valid = Mutex(true)
    public var isValid: Bool { valid.withLock { $0 } }
    fileprivate func revoke() { valid.withLock { $0 = false } }
  }

  private var isDue = false
  private var isFinished = false
  private var pauses = 0
  private var current: (permit: Permit, task: Task<Void, Never>)?
  private let work: @MainActor (Permit) async -> Void

  /// `work` asks its permit before and after every look at the disk.
  public init(_ work: @escaping @MainActor (Permit) async -> Void) { self.work = work }

  public var isRunning: Bool { current != nil }

  /// Starts the work unless it has been done or runs already. During a pause it
  /// starts after the last `resume`.
  public func begin() {
    isDue = true
    startIfWanted()
  }

  /// Each needs one `resume`. Two removals can overlap, when the first was
  /// cancelled but its work hasn't stopped yet.
  public func pause() {
    pauses += 1
    current?.permit.revoke()
  }

  public func resume() {
    pauses -= 1
    // Work that is still stopping starts again when it has.
    startIfWanted()
  }

  /// Returns once no run is left, however many wait for that.
  public func waitUntilStopped() async {
    while let task = current?.task { await task.value }
  }

  private func startIfWanted() {
    guard isDue, !isFinished, pauses == 0, current == nil else { return }
    let permit = Permit()
    let task = Task {
      if permit.isValid { await work(permit) }
      current = nil
      if permit.isValid { isFinished = true }
      startIfWanted()
    }
    current = (permit, task)
  }
}
