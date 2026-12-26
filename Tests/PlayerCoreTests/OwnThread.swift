import Foundation

/// Runs something that blocks on a thread of its own, and waits without holding a
/// test thread. Whatever ends the wait may need that one, and Swift can have as few
/// as one. The shared dispatch queues are no way out, because blocked jobs of the
/// app itself can take all their threads. So throw from here, and check outside:
/// `#expect` doesn't know which test this belongs to.
///
/// Cancelling the test doesn't end `work`, so it needs a limit of its own that is
/// shorter than the suite's.
func onOwnThread<Value: Sendable>(
  _ work: @escaping @Sendable () throws -> Value
) async throws -> Value {
  try await withCheckedThrowingContinuation { continuation in  // test-wait-ok Each caller's work has a limit.
    Thread.detachNewThread { continuation.resume(with: Result { try work() }) }
  }
}
