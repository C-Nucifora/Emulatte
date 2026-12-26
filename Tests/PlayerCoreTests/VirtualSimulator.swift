import Foundation
import Testing
import TestSupport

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
  // The simulator can inherit a blocked or ignored SIGTERM from the test runner.
  @Sendable func stop() {
    EngineExit.signals(for: simulator)?(SIGKILL)
  }
  defer { if simulator.isRunning { stop() } }
  try await withTaskCancellationHandler {
    let failure: (any Error)?
    do {
      let ready: Data = try await bounded {
        try await withCheckedThrowingContinuation { continuation in
          Thread.detachNewThread {
            continuation.resume(with: Result { try readReadySignal(output.fileHandleForReading) })
          }
        }
      }
      try Task.checkCancellation()
      try #require(ready == Data(".".utf8))
      try await test(input.fileHandleForWriting)
      failure = nil
    } catch {
      stop()
      failure = error
    }

    input.fileHandleForWriting.closeFile()
    // A cancelled test would stop iterating the stream before the child exits.
    let status = try await bounded(throughCancellation: true) {
      await statuses.first { _ in true }
    }
    if let failure { throw failure }
    try Task.checkCancellation()
    #expect(simulator.terminationReason == .exit)
    #expect(status == 0)
  } onCancel: {
    stop()
  }
}

// Cancelling a task cannot interrupt a pipe read. Wait for data or EOF on the
// only reader, with its own deadline in case a child keeps the pipe open.
private func readReadySignal(_ reader: FileHandle) throws -> Data {
  var pipe = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
  let deadline = DispatchTime.now() + .seconds(45)
  while true {
    let now = DispatchTime.now()
    guard now < deadline else { throw POSIXError(.ETIMEDOUT) }
    let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
    let ready = poll(&pipe, 1, Int32((remaining + 999_999) / 1_000_000))
    if ready > 0 { return reader.availableData }
    if ready == 0 { throw POSIXError(.ETIMEDOUT) }
    if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }
}
