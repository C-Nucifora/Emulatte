/// Runs one piece of work at a time. New work cancels the last and waits until
/// it has really ended, because some steps can't stop halfway. Without the wait,
/// a cancelled cleanup could delete or save something after its successor did.
@MainActor
public final class LatestTask {
  private var last: Task<Void, Never>?

  public init() {}

  @discardableResult
  public func run(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    let previous = last
    previous?.cancel()
    let task = Task {
      await previous?.value
      await work()
    }
    last = task
    return task
  }
}
