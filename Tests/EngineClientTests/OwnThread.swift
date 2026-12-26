#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

/// Runs something that blocks on a thread of its own, and waits without holding a
/// test thread. Whatever ends the wait may need that one, and Swift can have as few
/// as one. The shared dispatch queues are no way out, because blocked jobs of the
/// app itself can take all their threads. So throw from here, and check outside:
/// `#expect` doesn't know which test this belongs to.
///
/// Name every socket that `work` can block on. Cancelling the test shuts them down,
/// which ends the call. Nothing else would, and the test's time limit would report
/// a failure and then wait for ever.
///
/// They must stay open until this returns, so `work` can't close them. The number of
/// a closed one can belong to another test's socket by then. To end a message, use
/// `shutdown` with `SHUT_WR`.
///
/// A cancelled test gets an error, whatever `work` found. The end of a connection
/// that this caused must not look like one that the test expects.
func onOwnThread<Value: Sendable>(
  endedBy sockets: Int32..., work: @escaping @Sendable () throws -> Value
) async throws -> Value {
  try await withTaskCancellationHandler {
    let value = try await withCheckedThrowingContinuation { continuation in  // test-wait-ok Cancelling ends the call.
      Thread.detachNewThread { continuation.resume(with: Result { try work() }) }
    }
    try Task.checkCancellation()
    return value
  } onCancel: {
    for socket in sockets { _ = shutdown(socket, Int32(SHUT_RDWR)) }
  }
}

/// Lets a test that waits for the code under test end at its time limit. Awaiting a
/// task ignores that this test was cancelled, so it has to end what the task waits
/// for. `atTimeLimit` says how.
struct EndsAtTimeLimit: SuiteTrait, TestTrait, TestScoping {
  fileprivate final class Endings: Sendable {
    private struct State {
      var isOver = false
      var all: [@Sendable () -> Void] = []
    }
    private let state = Mutex(State())

    func add(_ end: @escaping @Sendable () -> Void) {
      let isOver = state.withLock { state in
        if !state.isOver { state.all.append(end) }
        return state.isOver
      }
      if isOver { end() }
    }
    func run() {
      let all = state.withLock { state in
        state.isOver = true
        defer { state.all = [] }
        return state.all
      }
      for end in all { end() }
    }
  }
  @TaskLocal fileprivate static var endings: Endings?

  var isRecursive: Bool { true }

  func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    let endings = Endings()
    try await Self.$endings.withValue(endings) {
      try await withTaskCancellationHandler {
        try await function()
      } onCancel: {
        endings.run()
      }
    }
  }
}

extension Trait where Self == EndsAtTimeLimit {
  static var endsAtTimeLimit: Self { Self() }
}

/// Only for a suite with `.endsAtTimeLimit`.
func atTimeLimit(_ end: @escaping @Sendable () -> Void) {
  guard let endings = EndsAtTimeLimit.endings else {
    Issue.record("This suite needs the trait endsAtTimeLimit.")
    return
  }
  endings.add(end)
}

/// Waits for something that can't be cancelled, such as a panel that has to be free
/// before it returns. If this test is cancelled first, it leaves that behind.
///
/// What is left can keep a continuation, a task or an actor and suspended state for
/// as long as the process lives. It holds no thread. If something resumes it later,
/// it goes on as if nothing had been cancelled. So give it a way to end, such as a
/// gate that `atTimeLimit` opens, and use this only where there is none.
func unlessCancelled<Value: Sendable>(
  _ work: @escaping @Sendable () async -> Value
) async throws -> Value {
  let (values, sink) = AsyncStream.makeStream(of: Value.self)
  Task {
    sink.yield(await work())
    sink.finish()
  }
  for await value in values { return value }
  throw CancellationError()
}
