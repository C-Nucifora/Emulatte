import Foundation
import FrameMemory
import Metal
import Testing
import TestSupport

/// Some launchd sessions refuse to register names from ordinary processes.
private let canRegister: Bool = {
  let port = player_broker_open("org.local.emulatte.test.\(UUID().uuidString)")
  guard port != 0 else { return false }
  player_broker_close(port)
  return true
}()

private final class TestBundle {}

@Suite(
  "Surface handoff between processes", .timeLimit(.minutes(1)),
  .enabled(if: canRegister, "This session cannot register bootstrap names"),
  .enabled(if: MTLCreateSystemDefaultDevice() != nil, "This Mac has no Metal device"))
struct SurfaceHandoffTests {
  /// The probe runs a producer, a consumer and an intruder as three processes. It
  /// exits with 0 only if the intruder got nothing, the consumer found the
  /// service by name and saw the right pixels, and refresh, fallback to the ring
  /// and late commands for the retired pool all worked.
  @Test func probeCompletesTheProtocolAcrossProcesses() async throws {
    let products = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
    let probe = products.appending(path: "SurfaceProbe")
    try #require(FileManager.default.isExecutableFile(atPath: probe.path), "No \(probe.path)")
    let process = Process()
    // A child can inherit the probe's output. Neither a full pipe nor a
    // missing EOF should keep the test waiting after the probe exits.
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let output = try FileHandle(forWritingTo: file)
    defer { try? output.close() }
    let (exited, exit) = AsyncStream.makeStream(of: Void.self)
    process.terminationHandler = { _ in exit.finish() }
    process.executableURL = probe
    process.arguments = ["check"]
    process.standardOutput = output
    process.standardError = output
    try process.run()
    defer { if process.isRunning { process.terminate() } }
    try await bounded { for await _ in exited {} }
    let data = try Data(contentsOf: file)
    #expect(
      process.terminationReason == .exit && process.terminationStatus == 0,
      "\(String(decoding: data, as: UTF8.self))")
  }
}
