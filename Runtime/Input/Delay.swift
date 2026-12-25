/// Does something once after a wait. Tests put a clock of their own in its place, so that what
/// they check does not depend on how fast the Mac is.
@MainActor
struct Delay {
  typealias Action = @MainActor () -> Void

  /// Starts a wait. The result cancels it.
  let start: @MainActor (Duration, @escaping Action) -> Action

  static let realTime = Delay(start: { duration, action in
    let wait = Task { @MainActor in
      try? await Task.sleep(for: duration)
      if !Task.isCancelled { action() }
    }
    return { wait.cancel() }
  })
}
