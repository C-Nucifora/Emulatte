#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Synchronization

/// One launcher's link, as far as `LauncherLinks` has to know it.
public protocol LauncherLink: AnyObject, Sendable {
  var process: pid_t { get }
  /// Can be called more than once, on any thread.
  func close()
}

/// The links to the launchers that run, one for each process.
///
/// What a launcher can make the manager hold is limited for each link. So a second
/// link has to end the first, with everything that it held. Otherwise a launcher
/// that was taken over could open links until the manager has no files left.
public final class LauncherLinks<Link: LauncherLink>: Sendable {
  private struct State {
    var last = 0
    var live: [pid_t: (number: Int, link: Link)] = [:]
  }
  private let state = Mutex(State())

  public init() {}

  /// The place of a request for a link. Ask in the order in which they arrive. The
  /// checks after that can overtake each other.
  public func next() -> Int {
    state.withLock { state in
      state.last += 1
      return state.last
    }
  }

  /// Ends the older link of the same process. False if this one is the older, which
  /// its launcher no longer waits for.
  public func open(_ link: Link, number: Int) -> Bool {
    let (isNewest, old) = state.withLock { state -> (Bool, Link?) in
      let live = state.live[link.process]
      if let live, live.number > number { return (false, nil) }
      state.live[link.process] = (number, link)
      return (true, live?.link)
    }
    old?.close()
    return isNewest
  }

  /// Forgets a link that has ended, but not one that has taken its place.
  public func ended(_ link: Link) {
    state.withLock { if $0.live[link.process]?.link === link { $0.live[link.process] = nil } }
  }

  /// Closes the link of a process that has ended. `hasExited` says whether it is that
  /// one, because its number can belong to another by now.
  public func close(process: pid_t, if hasExited: (Link) -> Bool) {
    guard let link = state.withLock({ $0.live[process]?.link }), hasExited(link) else { return }
    link.close()
  }

  public func closeAll() {
    let all = state.withLock { state in
      defer { state.live = [:] }
      return state.live.values.map(\.link)
    }
    for link in all { link.close() }
  }
}
