import Darwin
import Foundation
import Testing

@testable import EngineClient

@Suite("Control connection peer")
struct SurfacePeerTests {
  @Test func aProcessStartTimeStopsMatchingAfterExit() throws {
    let input = Pipe()
    let child = Process()
    child.executableURL = URL(filePath: "/bin/cat")
    child.standardInput = input
    child.standardOutput = FileHandle.nullDevice
    try child.run()
    let pid = child.processIdentifier
    let started = EnginePeer.startTime(of: pid)
    input.fileHandleForWriting.closeFile()
    child.waitUntilExit()
    #expect(child.terminationStatus == 0)
    #expect(started != nil)
    #expect(EnginePeer.startTime(of: pid) != started)
  }

  @Test func identifiesTheProcessThatListens() throws {
    let path = FileManager.default.temporaryDirectory
      .appending(path: "peer-\(UUID().uuidString.prefix(8)).sock").path
    defer { unlink(path) }
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(listener >= 0)
    defer { close(listener) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    try #require(bound == 0 && listen(listener, 1) == 0)

    let control = try EngineControl(socketPath: path)
    defer { control.close() }
    let token = try #require(control.peer)
    #expect(pid_t(bitPattern: token.val.5) == getpid())
    #expect(token.val.1 == geteuid())
    #expect(token.matches(token, process: getpid()))
    #expect(!token.matches(token, process: getppid()))
    var other = token
    other.val.5 &+= 1
    #expect(!other.matches(token, process: other.process))
    var reused = token
    reused.val.7 &+= 1
    #expect(!reused.matches(token, process: getpid()))
  }

  /// Starts a real listener, as our child or as the child of a shell.
  private func answer(viaShell: Bool, _ test: (Int32) throws -> Void) async throws {
    let path = FileManager.default.temporaryDirectory
      .appending(path: "peer-\(UUID().uuidString.prefix(8)).sock").path
    defer { unlink(path) }
    let process = Process()
    // With -d, closing the control socket ends nc. Never signal a PID from
    // the shell or wait on a pipe it might leave open.
    if viaShell {
      process.executableURL = URL(filePath: "/bin/sh")
      process.arguments = ["-c", "/usr/bin/nc -d -lU \"$0\"; exit $?", path]
    } else {
      process.executableURL = URL(filePath: "/usr/bin/nc")
      process.arguments = ["-d", "-lU", path]
    }
    process.standardOutput = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    var connected = false
    defer { if !connected, process.isRunning { process.terminate() } }
    for attempt in 0... {
      do {
        let control = try EngineControl(socketPath: path)
        connected = true
        defer { control.close() }
        let token = try #require(control.peer)
        if viaShell {
          #expect(EnginePeer.parent(of: token.process) == process.processIdentifier)
        } else {
          #expect(token.process == process.processIdentifier)
        }
        return try test(token.process)
      } catch EngineError.cannotConnect where attempt < 1000 && process.isRunning {
        try await Task.sleep(for: .milliseconds(10))
      }
    }
  }

  private var rule: EnginePeerRule {
    EnginePeerRule(ownID: getpid(), parent: EnginePeer.parent, isManager: { _ in false })
  }

  @Test func acceptsAListenerThisProcessStarted() async throws {
    try await answer(viaShell: false) { #expect(rule.accepts($0)) }
  }

  @Test func refusesTheSameProgramWhenAnotherProcessStartedIt() async throws {
    try await answer(viaShell: true) { #expect(!rule.accepts($0)) }
  }

  @Test func aConnectionWithoutAKnownPeerIsRefused() throws {
    var ends: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
    defer { ends.forEach { close($0) } }
    let isThisProcess = EnginePeer.accepts(ends[0]) { $0.process == getpid() }
    #expect(isThisProcess)
    let refused = EnginePeer.accepts(ends[0]) { _ in false }
    #expect(!refused)
    let file = open("/dev/null", O_RDONLY)
    defer { close(file) }
    let unknown = EnginePeer.accepts(file) { _ in true }
    #expect(!unknown)
  }
}
