import EngineClient
import Foundation
import Synchronization
import Testing
import TestSupport

@testable import PlayerCore

private final class DeadlineTestBundle {}

@Suite("Waiting for a deadline", .timeLimit(.minutes(2)))
struct DeadlineTests {
  private struct Late: Error {}

  /// The probe holds its own Swift workers. It runs a real main loop because
  /// the test runner can need a Swift worker to resume even a main actor task.
  @Test(arguments: ["request", "quit"])
  func deadlineReachesTheMainActorUnderLoad(_ operation: String) async throws {
    #if os(macOS)
      let products = Bundle(for: DeadlineTestBundle.self).bundleURL.deletingLastPathComponent()
    #else
      let products = URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
    #endif
    let probe = Process()
    probe.executableURL = products.appending(path: "DeadlineProbe")
    probe.arguments = [operation]
    let (exited, exit) = AsyncStream<Void>.makeStream()
    probe.terminationHandler = { _ in exit.finish() }
    try launchProcess(probe)
    defer { EngineExit.signals(for: probe)?(SIGKILL) }
    try await bounded(.seconds(100)) { for await _ in exited {} }
    #expect(probe.terminationReason == .exit && probe.terminationStatus == 0)
  }

  @Test func aTimeoutCancelsTheRequestBeforeReturning() async throws {
    let deadline = ManualDeadline()
    let cancelled = Mutex(false)
    // The request cannot finish until the test releases this separate task.
    let (waiting, end) = AsyncStream<Void>.makeStream()
    let stuck = Task { for await _ in waiting {} }
    defer { end.finish() }
    let observed = try await bounded {
      try await QueueDeadline.$schedule.withValue(deadline.schedule) {
        do {
          try await withDeadline(.milliseconds(100), throwing: Late()) {
            await withTaskCancellationHandler {
              deadline.fire()
              await stuck.value
            } onCancel: {
              cancelled.withLock { $0 = true }
            }
          }
          return false
        } catch is Late {
          return cancelled.withLock { $0 }
        }
      }
    }
    #expect(observed)
  }

  @Test func aReplyWinsAndCancellationDoesNotWaitForWork() async throws {
    let value = try await bounded {
      try await withDeadline(.seconds(60), throwing: Late()) { 7 }
    }
    #expect(value == 7)

    let (started, start) = AsyncStream<Void>.makeStream()
    let (waiting, end) = AsyncStream<Void>.makeStream()
    defer { end.finish() }
    let caller = Task {
      try await withDeadline(.seconds(60), throwing: Late()) {
        start.finish()
        for await _ in waiting {}
      }
    }
    defer { caller.cancel() }
    try await bounded { for await _ in started {} }
    caller.cancel()
    await #expect(throws: CancellationError.self) { try await bounded { try await caller.value } }
  }
}
