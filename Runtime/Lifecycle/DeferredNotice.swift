/// One notice that waits until its window is free. By then it may no longer matter.
@MainActor
public final class DeferredNotice {
  private var waiting: Task<Void, Never>?

  public init() {}

  /// Calls `show` once `isBusy` is false. Nothing is shown if the window has closed,
  /// which `isGone` tells, or after `drop`. A newer notice replaces this one.
  ///
  /// The window has to be free twice in a row, because one sheet can follow another
  /// and the notice must not get between them.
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
