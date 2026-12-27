import Dispatch
import Foundation
import Synchronization

/// One test holds them at a time, so that two cannot each hold part.
private let oneHolder = DispatchSemaphore(value: 1)

private func hold(until release: DispatchSemaphore) {
  release.wait() // test-wait-ok Only the thread that holds them releases it.
}

/// Runs `body` while every Swift thread for tasks of the default priority is held. Call it on a
/// thread of the test's own, since it blocks. `throughout` says that a task queued before `body`
/// still had not run after it. It holds every other test up too, so keep `body` short.
func whileSwiftThreadsAreHeld<Value>(_ body: () -> Value) -> (value: Value, throughout: Bool) {
  oneHolder.wait() // test-wait-ok The caller's thread is its own.
  defer { oneHolder.signal() }
  let width = ProcessInfo.processInfo.activeProcessorCount
  let started = DispatchSemaphore(value: 0)
  let release = DispatchSemaphore(value: 0)
  for _ in 0..<width {
    Task.detached {
      started.signal()
      hold(until: release)
    }
  }
  defer { for _ in 0..<width { release.signal() } }
  _ = started.wait(timeout: .now() + 30) // test-wait-ok The caller's thread is its own.
  // Swift may have fewer threads than the Mac has processors, so stop when no more start.
  for _ in 1..<width {
    if started.wait(timeout: .now() + 1) == .timedOut { break } // test-wait-ok As above.
  }
  let ran = Mutex(false)
  Task.detached { ran.withLock { $0 = true } }
  let value = body()
  return (value, !ran.withLock { $0 })
}

/// The process ID that a helper wrote when it was ready. Blocks the calling thread.
func waitForProcessID(in marker: URL) throws -> pid_t {
  let deadline = ContinuousClock.now + .seconds(30)
  while ContinuousClock.now < deadline {
    if let text = try? String(contentsOf: marker, encoding: .utf8), let pid = pid_t(text) {
      return pid
    }
    usleep(10_000) // test-wait-ok The caller's thread is its own.
  }
  throw CocoaError(.fileNoSuchFile)
}
