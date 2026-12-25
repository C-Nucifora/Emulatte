import Foundation
import Testing

@testable import PlayerCore

func withVirtualSimulator(
  _ simulator: Process, test: (FileHandle) async throws -> Void
) async throws {
  let input = Pipe()
  let output = Pipe()
  simulator.standardInput = input
  simulator.standardOutput = output

  // Buffer the exit even if Python fails before it signals readiness.
  let (statuses, exit) = AsyncStream.makeStream(of: Int32.self)
  simulator.terminationHandler = { process in
    exit.yield(process.terminationStatus)
    exit.finish()
  }
  try Task.checkCancellation()
  try launchProcess(simulator)
  try await withTaskCancellationHandler {
    let failure: (any Error)?
    do {
      let ready = await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          continuation.resume(returning: output.fileHandleForReading.availableData)
        }
      }
      try Task.checkCancellation()
      try #require(ready == Data(".".utf8))
      try await test(input.fileHandleForWriting)
      failure = nil
    } catch {
      failure = error
    }

    input.fileHandleForWriting.closeFile()
    // A cancelled test would stop iterating the stream before the child exits.
    let status = await Task { await statuses.first { _ in true } }.value
    if let failure { throw failure }
    try Task.checkCancellation()
    #expect(simulator.terminationReason == .exit)
    #expect(status == 0)
  } onCancel: {
    // The simulator can inherit a blocked or ignored SIGTERM from the test runner.
    EngineExit.signals(for: simulator)?(SIGKILL)
  }
}
