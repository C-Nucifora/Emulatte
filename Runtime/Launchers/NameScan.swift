#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Dispatch
import Synchronization

/// Collects names from places that may never answer, such as a network volume.
/// Nobody can interrupt a call to one of those, so whoever waits gives up instead.
///
/// The search goes on in the background, and there is never more than one. Later
/// callers join it, so that a dead volume costs one thread and one wait.
final class NameScan: Sendable {
  /// What was found in time. Any name that is missing from an incomplete result
  /// is unknown. That doesn't mean that nothing has it.
  struct Found: Equatable {
    var names: [String]
    var isComplete: Bool
  }

  private final class Run: Sendable {
    let start = SuspendingClock.now
    let found = Mutex(Found(names: [], isComplete: false))
  }
  private let current = Mutex<Run?>(nil)

  /// Blocks this thread until the search ends, for `limit` since it began, or while
  /// `isWanted`. The search calls `add` for every name as soon as it has it.
  func names(
    within limit: Duration, isWanted: () -> Bool = { true },
    search: @escaping @Sendable (_ add: (String) -> Void) -> Void
  ) -> Found {
    let (run, isNew) = current.withLock { current in
      if let current { return (current, false) }
      let run = Run()
      current = run
      return (run, true)
    }
    if isNew {
      DispatchQueue.global(qos: .userInitiated).async {
        search { name in run.found.withLock { $0.names.append(name) } }
        self.current.withLock { $0 = nil }
        run.found.withLock { $0.isComplete = true }
      }
    }
    while true {
      let found = run.found.withLock { $0 }
      if found.isComplete || !isWanted() || SuspendingClock.now >= run.start + limit { return found }
      usleep(5000)
    }
  }
}
