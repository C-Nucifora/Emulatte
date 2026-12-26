import Dispatch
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

  /// Returns when the attempt has ended or after `limit`. An attempt that is under
  /// way is waited for instead of starting another.
  ///
  /// - Parameters:
  ///   - isDeleted: Whether an instance is certainly gone. Runs in the background.
  ///   - keep: Saves the claims of the given instances from the given ledger. It
  ///     runs on the main actor and must not look at files.
  public func run(
    _ ledger: LauncherLedger, within limit: Duration? = nil,
    isDeleted: @escaping @Sendable (String) -> Bool,
    removeLauncher: @escaping @Sendable (_ instance: String, _ id: String) throws -> Void,
    keep: @escaping @MainActor ([String], LauncherLedger) -> Void
  ) async {
    guard Self.mayBeNeeded(ledger) || isRunning else { return }
    if current == nil { start(ledger, isDeleted, removeLauncher, keep) }
    guard let attempt = current else { return }
    let (ended, end) = AsyncStream.makeStream(of: Void.self)
    waiting.append { end.finish() }
    let deadline = limit.map { limit in
      Task {
        do { try await Task.sleep(for: limit) } catch { return }
        attempt.invalidate()
        end.finish()
      }
    }
    for await _ in ended {}
    deadline?.cancel()
  }

  /// For whoever is about to remove what an attempt works on. Check `isRunning`
  /// too, because one file operation may still be going on.
  public func invalidate() { current?.invalidate() }

  private func start(
    _ ledger: LauncherLedger, _ isDeleted: @escaping @Sendable (String) -> Bool,
    _ removeLauncher: @escaping @Sendable (String, String) throws -> Void,
    _ keep: @escaping @MainActor ([String], LauncherLedger) -> Void
  ) {
    let attempt = Attempt()
    current = attempt
    DispatchQueue.global(qos: .userInitiated).async {
      var updated = ledger
      let tried = updated.retryCleanup(
        where: { attempt.isWanted && isDeleted($0) }, removeLauncher: removeLauncher)
      // An instance that is back can have listed its apps since, and then the
      // current ledger knows better.
      let gone = tried.filter { attempt.isWanted && isDeleted($0) }
      Task { @MainActor [updated] in
        if attempt.isWanted, !gone.isEmpty { keep(gone, updated) }
        self.current = nil
        let waiting = self.waiting
        self.waiting = []
        for resume in waiting { resume() }
      }
    }
  }
}
