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

  /// The drop that an import belongs to. Ask in the order of the requests.
  public var current: Int { state.withLock { $0.number } }

  /// The end of that drop calls `cancel`, at once if it is over.
  public func onEnd(of drop: Int, cancel: @escaping @Sendable () -> Void) {
    let isOver = state.withLock { state in
      if state.number == drop { state.cancels.append(cancel) }
      return state.number != drop
    }
    if isOver { cancel() }
  }

  /// Called in request order, after taking the names for a delivery.
  package func track(_ task: Task<Void, Never>, for request: LinkRequest, in drop: Int) {
    switch request {
    case .importFile:
      onEnd(of: drop) { task.cancel() }
    case .deliver(text: nil):
      // Taking the names ended the imports. A later cancel must still stop the
      // display lookup. WindowPanels lets an offer already sent to Android finish.
      onEnd(of: current) { task.cancel() }
    default: break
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

  /// Stops pending copies or a display lookup and returns the files that arrived.
  @discardableResult public func end() -> [String] {
    let old = state.withLock { state in
      defer { state = State(number: state.number + 1) }
      return state
    }
    for cancel in old.cancels { cancel() }
    return old.names
  }
}
