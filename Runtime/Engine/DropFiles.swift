import Synchronization

/// The files of the drop that is under way in one window. They go to Android one
/// by one, and the app hears about them together.
public final class DropFiles: Sendable {
  private struct State {
    /// Changes when a drop ends, so that a late import isn't added to the next.
    var number = 0
    var names: [String] = []
    var cancels: [@Sendable () -> Void] = []
  }
  private let state = Mutex(State())

  public init() {}

  /// Names the drop that an import belongs to. The end of the drop calls `cancel`.
  public func begin(cancel: @escaping @Sendable () -> Void) -> Int {
    state.withLock { state in
      state.cancels.append(cancel)
      return state.number
    }
  }

  /// False if that drop is over.
  public func arrived(_ name: String, for drop: Int) -> Bool {
    state.withLock { state in
      guard state.number == drop else { return false }
      state.names.append(name)
      return true
    }
  }

  /// Stops what still copies and returns the files that arrived.
  @discardableResult public func end() -> [String] {
    let old = state.withLock { state in
      defer { state = State(number: state.number + 1) }
      return state
    }
    for cancel in old.cancels { cancel() }
    return old.names
  }
}
