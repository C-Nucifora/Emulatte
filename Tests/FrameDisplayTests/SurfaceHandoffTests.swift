import Foundation
import FrameMemory
import Metal
import Testing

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
  @Test func probeCompletesTheProtocolAcrossProcesses() throws {
    let products = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent()
    let probe = products.appending(path: "SurfaceProbe")
    try #require(FileManager.default.isExecutableFile(atPath: probe.path), "No \(probe.path)")
    let process = Process()
    let output = Pipe()
    process.executableURL = probe
    process.arguments = ["check"]
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(
      process.terminationReason == .exit && process.terminationStatus == 0,
      "\(String(decoding: data, as: UTF8.self))")
  }
}
