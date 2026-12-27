import Darwin
import Foundation
import FrameMemory
import Metal
import TestSupport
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
  @Test func probeCompletesTheProtocolAcrossProcesses() async throws {
    try await runProbe(["check"], expecting: 0)
  }
}

/// A leftover socket looks like a usable endpoint until connect(). The
/// probe must not rewrite a display lease before it has an engine.
@Test func aStaleControlSocketLeavesTheDisplayLeaseAlone() async throws {
  let files = FileManager.default
  let root = files.temporaryDirectory.appending(path: "probe-\(UUID().uuidString.prefix(10))")
  try files.createDirectory(
    at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? files.removeItem(at: root) }
  let displays = root.appending(path: "Displays")
  try files.createDirectory(at: displays, withIntermediateDirectories: false)
  let lease = displays.appending(path: "0.lock")
  let original = Data("previous owner".utf8)
  try original.write(to: lease)
  let arguments = ["real-guest", "--runtime", root.path, "--support", root.path]
  try await runProbe(arguments, expecting: 2)
  #expect(try Data(contentsOf: lease) == original)

  let path = root.appending(path: "control.sock").path
  var address = sockaddr_un()
  address.sun_family = sa_family_t(AF_UNIX)
  try #require(path.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
  withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
  let fd = socket(AF_UNIX, SOCK_STREAM, 0)
  try #require(fd >= 0)
  let result = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
  }
  close(fd)
  try #require(result == 0)
  try await runProbe(arguments, expecting: 2)
  #expect(try Data(contentsOf: lease) == original)
}

private func runProbe(_ arguments: [String], expecting status: Int32) async throws {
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
  process.arguments = arguments
  process.standardOutput = output
  process.standardError = output
  try process.run()
  defer { if process.isRunning { process.terminate() } }
  try await bounded { for await _ in exited {} }
  let data = try Data(contentsOf: file)
  #expect(
    process.terminationReason == .exit && process.terminationStatus == status,
    "\(String(decoding: data, as: UTF8.self))")
}
