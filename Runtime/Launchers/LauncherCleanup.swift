// The standalone window driver builds the launcher files without the engine or quit handling.
#if canImport(EngineClient)
import Dispatch
import EngineClient
import Synchronization

/// Tries leftover launchers again, one attempt at a time.
///
/// The disk can stall, so nothing here looks at files on the main actor. That
/// keeps the deadline able to fire. An attempt that is no longer wanted stops
/// before its next launcher, and its result is dropped. Every claim then stays,
/// and trying a launcher twice does no harm.
@MainActor
public final class LauncherCleanup {
  private final class Attempt: Sendable {
    private let valid = Mutex(true)
    var isWanted: Bool { valid.withLock { $0 } }
    func invalidate() { valid.withLock { $0 = false } }
  }

  private var current: Attempt?
  private var waiting: [@MainActor () -> Void] = []

  public init() {}

  /// True until the attempt has really stopped, also after its deadline.
  public var isRunning: Bool { current != nil }

  /// Whether there may be anything to do. Only the disk knows for certain.
  public static func mayBeNeeded(_ ledger: LauncherLedger) -> Bool {
    !ledger.deleted(where: { _ in true }).isEmpty
  }

  /// What the callbacks of one attempt get.
  public struct Work: Sendable {
    /// Moves one launcher. Ask `isWanted` after every look at the disk and right
    /// before every move, because a look can stall past the deadline.
    public typealias Remove =
      @Sendable (_ instance: String, _ id: String, _ isWanted: @Sendable () -> Bool) throws -> Void
    /// Saves the claims of these instances. It runs on the main actor and must not
    /// look at files. `snapshot` is the ledger that the attempt started from.
    public typealias Keep =
      @MainActor (_ gone: [String], _ updated: LauncherLedger, _ snapshot: LauncherLedger) -> Void

    let isDeleted: @Sendable (String) -> Bool
    let remove: Remove
    let keep: Keep

    /// `isDeleted` says whether an instance is certainly gone, in the background.
    public init(
      isDeleted: @escaping @Sendable (String) -> Bool, remove: @escaping Remove,
      keep: @escaping Keep
    ) {
      self.isDeleted = isDeleted
      self.remove = remove
      self.keep = keep
    }
  }

  /// When to stop waiting. Tests decide that themselves, after a signal, because a
  /// busy machine can use up any time before the work has even begun.
  struct Deadline {
    let isOver: @Sendable () -> Bool
    /// Calls its argument once the time is up, and returns what calls that off.
    let whenOver: @Sendable (@escaping @Sendable () -> Void) -> @Sendable () -> Void

    init(isOver: @escaping @Sendable () -> Bool, wait: @escaping @Sendable () async throws -> Void) {
      self.isOver = isOver
      whenOver = { act in
        let task = Task {
          do {
            try await wait()
            try Task.checkCancellation()
          } catch { return }
          act()
        }
        return { task.cancel() }
      }
    }

    /// Time asleep doesn't count. A queue counts it, so that quit doesn't wait for Swift's threads.
    init(after limit: Duration) {
      let end = SuspendingClock.now + limit
      isOver = { end <= SuspendingClock.now }
      whenOver = { act in
        let timer = QueueDeadline(after: end - SuspendingClock.now, act)
        return { timer.cancel() }
      }
    }
  }

  /// Returns when everything that is gone by now has had its attempt, or after
  /// `limit`. An attempt that is under way ends first. It can have started before
  /// the last instance went, so another one follows with the latest claims.
  public func run(
    within limit: Duration? = nil, latest: @MainActor () -> LauncherLedger, _ work: Work
  ) async {
    await run(until: limit.map(Deadline.init(after:)), latest: latest, work)
  }

  func run(until deadline: Deadline?, latest: @MainActor () -> LauncherLedger, _ work: Work) async {
    if isRunning {
      await waitForEnd(until: deadline)
      guard !isRunning else { return }
    }
    let ledger = latest()
    guard Self.mayBeNeeded(ledger) else { return }
    if let deadline, deadline.isOver() { return }
    // Somebody else can have started one while this waited.
    if !isRunning { start(ledger, work) }
    await waitForEnd(until: deadline)
  }

  /// For whoever is about to remove what an attempt works on. Returns once no file
  /// operation of it is left.
  public func stop() async {
    current?.invalidate()
    await waitForEnd(until: nil)
  }

  private func waitForEnd(until deadline: Deadline?) async {
    guard let attempt = current else { return }
    let end = FirstAnswer<Void>()
    waiting.append { end.give(.success(())) }
    let callOff = deadline?.whenOver {
      attempt.invalidate()
      end.give(.success(()))
    }
    await end.value(cancelled: ())
    callOff?()
  }

  private func start(_ snapshot: LauncherLedger, _ work: Work) {
    let attempt = Attempt()
    current = attempt
    DispatchQueue.global(qos: .userInitiated).async {
      // Asked before a look, which would be for nothing, and after it, because one
      // that stalls must not be followed by a move.
      let isGone: @Sendable (String) -> Bool = {
        attempt.isWanted && work.isDeleted($0) && attempt.isWanted
      }
      var updated = snapshot
      let tried = updated.retryCleanup(where: isGone) { instance, id in
        try work.remove(instance, id) { attempt.isWanted }
      }
      let gone = tried.filter(isGone)
      Task { @MainActor [updated] in
        if attempt.isWanted, !gone.isEmpty { work.keep(gone, updated, snapshot) }
        self.current = nil
        let waiting = self.waiting
        self.waiting = []
        for resume in waiting { resume() }
      }
    }
  }
}

/// A read-only check after an instance has gone to the Trash. Quit can leave
/// a stalled read behind. Only a complete, timely answer can dismiss the warning.
@MainActor
public final class LauncherOwnershipScan {
  private var stop: (() -> Void)?

  public init() {}

  public func abandon() { stop?() }

  public func run(_ scan: @escaping @Sendable (@Sendable () -> Bool) -> Bool) async -> Bool {
    await run(until: .init(after: .seconds(5)), scan)
  }

  func run(
    until deadline: LauncherCleanup.Deadline,
    _ scan: @escaping @Sendable (@Sendable () -> Bool) -> Bool
  ) async -> Bool {
    guard stop == nil, !deadline.isOver() else { return false }
    let stopped = Mutex(false)
    let wanted: @Sendable () -> Bool = { !stopped.withLock { $0 } && !deadline.isOver() }
    let answer = FirstAnswer<Bool>()
    stop = {
      stopped.withLock { $0 = true }
      answer.give(.success(false))
    }
    let callOff = deadline.whenOver { answer.give(.success(false)) }
    defer {
      callOff()
      abandon()
      stop = nil
    }
    DispatchQueue.global(qos: .userInitiated).async {
      answer.give(.success(wanted() && scan(wanted)))
    }
    return await answer.value(cancelled: false) && wanted()
  }
}
#endif
