/// One notice that waits until its window is free. By then it may no longer matter.
@MainActor
public final class DeferredNotice {
  /// Ends once the notice has appeared or can't any more.
  private(set) var waiting: Task<Void, Never>?

  public init() {}

  /// Calls `show` once `isBusy` is false. Nothing is shown if the window has closed,
  /// which `isGone` tells, or after `drop`. A newer notice replaces this one.
  ///
  /// The window has to be free at two looks in a row, because one sheet can follow
  /// another and the notice should not get between them. It still can if the window
  /// is free for longer than `interval`, and will after twice that time. The next
  /// sheet then waits until somebody has closed the notice.
  ///
  /// Sheets that keep coming put the notice off for as long as they do. All that
  /// goes on meanwhile is the look, and it ends with the window.
  public func post(
    lookingEvery interval: Duration = .milliseconds(100), isBusy: @escaping @MainActor () -> Bool,
    isGone: @escaping @MainActor () -> Bool, show: @escaping @MainActor () -> Void
  ) {
    drop()
    waiting = Task {
      var wasFree = false
      while !Task.isCancelled, !isGone() {
        let isFree = !isBusy()
        if isFree, wasFree { return show() }
        wasFree = isFree
        do { try await Task.sleep(for: interval) } catch { return }
      }
    }
  }

  /// The person has moved on.
  public func drop() {
    waiting?.cancel()
    waiting = nil
  }
}
