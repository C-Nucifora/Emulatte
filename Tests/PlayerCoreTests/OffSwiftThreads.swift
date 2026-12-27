import PlayerCore
import Testing

/// Runs tests that block or compute for seconds on threads of their own. On Swift's threads, of
/// which there is one for each processor, they hold up every other test. It changes where a test
/// runs and nothing about what it checks. Tasks that a test starts itself don't inherit it.
struct OffSwiftThreads: SuiteTrait, TestTrait, TestScoping {
  var isRecursive: Bool { true }

  func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    try await withTaskExecutorPreference(OwnThreadExecutor.shared) { try await function() }
  }
}

extension Trait where Self == OffSwiftThreads {
  static var offSwiftThreads: Self { OffSwiftThreads() }
}
