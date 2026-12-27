import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@Suite("Helper programs off Swift's threads", .timeLimit(.minutes(1)))
struct OwnThreadExecutorTests {
  private let shell = InstanceEngine(binary: URL(filePath: "/bin/sh"))

  /// One more slow helper than Swift has threads, each waiting for a file that only another task
  /// makes. Had they held Swift's threads, that task could not run, and each helper would reach
  /// its own limit instead. This holds with one thread for Swift tasks and with many.
  @Test func anotherTaskRunsWhileSlowHelpersDo() async throws {
    try await withTemporaryFolder { folder in
      let gate = folder.appending(path: "gate")
      let engine = shell
      let helpers = (0...ProcessInfo.processInfo.activeProcessorCount).map { _ in
        Task {
          try await onOwnThread {
            try engine.run(
              ["-c", "while [ ! -f \"$0\" ]; do sleep 0.02; done", gate.path],
              timeout: .seconds(20)).status
          }
        }
      }
      let other = Task { try Data().write(to: gate) }
      try await bounded { try await other.value }
      for helper in helpers {
        let status = try await bounded { try await helper.value }
        #expect(status == 0)
      }
    }
  }

  @Test func aHelperThatNeverExitsStillReachesItsLimit() async throws {
    let engine = shell
    await #expect(throws: PlayerError.self) {
      try await bounded {
        try await onOwnThread {
          _ = try engine.run(["-c", "exec sleep 600"], timeout: .milliseconds(300))
        }
      }
    }
  }

  /// Cancelling the caller ends the helper as before, also one that ignores the request.
  @Test func cancellingTheCallerEndsTheHelper() async throws {
    try await withTemporaryFolder { folder in
      let started = folder.appending(path: "started")
      let engine = shell
      let caller = Task {
        try await onOwnThread {
          _ = try engine.run(
            ["-c", "trap '' TERM; echo $$ > \"$0.new\" && mv \"$0.new\" \"$0\"; exec sleep 600",
             started.path],
            timeout: nil, grace: .milliseconds(300))
        }
      }
      try await bounded {
        while !FileManager.default.fileExists(atPath: started.path) {
          try await Task.sleep(for: .milliseconds(20))
        }
      }
      let pid = try #require(pid_t(
        try String(contentsOf: started, encoding: .utf8).trimmingCharacters(in: .newlines)))
      caller.cancel()
      let result = try await bounded { await caller.result }
      #expect(throws: CancellationError.self) { try result.get() }
      #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }
  }
}
