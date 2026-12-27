import AppLaunchers
import Dispatch
import EngineClient
import Foundation
import TestSupport

/// Hold only this process's Swift workers. The test runner remains free even
/// if a broken deadline never fires. Its outer guard can kill this process.
@main
private final class Probe: Sendable {
  private let started = DispatchSemaphore(value: 0)
  private let inspect = DispatchSemaphore(value: 0)
  private let observed = DispatchSemaphore(value: 0)
  private let returned = DispatchSemaphore(value: 0)

  @MainActor static func main() {
    let probe = Probe()
    // Use the priority that whileSwiftThreadsAreHeld occupies on both platforms.
    Task(priority: .medium) { @MainActor in await probe.run() }
    #if os(macOS)
      // Keep the main thread servicing the main queue, as in the app.
      RunLoop.main.add(NSMachPort(), forMode: .default)
      RunLoop.main.run()
      exit(1)
    #else
      dispatchMain()
    #endif
  }

  @MainActor private func run() async {
    let schedule = QueueDeadline.schedule
    await QueueDeadline.$schedule.withValue({ [self] limit, fire in
      Thread.detachNewThread { [self] in
        // Don't charge the deadline for starting the work or holding the pool.
        guard started.wait(timeout: .now() + 30) == .success else { exit(2) } // test-wait-ok Own thread.
        let result = whileSwiftThreadsAreHeld {
          schedule(limit) {
            fire()
            self.inspect.signal()
          }
          let end = DispatchTime.now() + 30
          guard observed.wait(timeout: end) == .success else { return 3 } // test-wait-ok Own thread.
          return returned.wait(timeout: end) == .success ? 0 : 4 // test-wait-ok Always release the workers.
        }
        exit(result.throughout ? Int32(result.value) : 5)
      }
    }) { @MainActor in
      switch CommandLine.arguments.last {
      case "request": await request()
      case "quit": await quit()
      default: exit(6)
      }
      MainActor.preconditionIsolated()
      #if os(macOS)
        precondition(Thread.isMainThread)
      #endif
      returned.signal()
    }
  }

  private struct Late: Error {}

  @MainActor private func request() async {
    let (waiting, end) = AsyncStream<Void>.makeStream()
    defer { end.finish() }
    do {
      try await withDeadline(.milliseconds(100), throwing: Late()) { [self] in
        await withTaskCancellationHandler {
          started.signal()
          for await _ in waiting {}
        } onCancel: {
          self.observed.signal()
        }
      }
      exit(7)
    } catch is Late {} catch { exit(8) }
  }

  @MainActor private func quit() async {
    var ledger = LauncherLedger()
    _ = ledger.update(["a/A"], instance: "/gone")
    let gone = ledger
    let cleanup = LauncherCleanup()
    let (moving, move) = AsyncStream<Void>.makeStream()
    let unstick = DispatchSemaphore(value: 0)
    defer { unstick.signal() }
    let work = LauncherCleanup.Work(
      isDeleted: { _ in true },
      remove: { [self] _, _, wanted in
        move.finish()
        started.signal()
        inspect.wait() // test-wait-ok The deadline signals the disk worker.
        if !wanted() { observed.signal() }
        unstick.wait() // test-wait-ok Quit releases the disk worker after it returns.
      }, keep: { _, _, _ in })
    // Quit finds an attempt already stalled, so its deadline cannot beat the stall.
    Task { @MainActor in await cleanup.run(latest: { gone }, work) }
    for await _ in moving {}
    await cleanup.run(within: .milliseconds(100), latest: { gone }, work)
    guard cleanup.isRunning else { exit(9) }
  }
}
