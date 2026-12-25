import EngineClient
import Foundation
import PlayerCore

enum SampleGuest {
  @MainActor
  static func exercise(_ session: ProbeSession, windows: Bool) async throws {
    // Darwin's sockaddr_un path includes the temporary directory and the socket name.
    let root = FileManager.default.temporaryDirectory
    var name = Array(root.appending(path: "vdm.XXXXXX").path.utf8CString)
    let path = name.withUnsafeMutableBufferPointer { buffer in
      mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
    }
    guard let path else { throw ProbeError("Cannot create the test runtime.") }
    let runtime = URL(fileURLWithPath: path, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: runtime) }
    guard
      runtime.appending(path: "vsock.sock").path.utf8.count
        < MemoryLayout.size(ofValue: sockaddr_un().sun_path)
    else { throw ProbeError("The temporary path is too long for a Unix socket.") }

    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appending(path: "Acceptance/window_probe_guest.py")
    let child = Process()
    let input = Pipe()
    let output = Pipe()
    let (exits, ended) = AsyncStream<Int32>.makeStream()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    child.arguments = ["python3", "-IB", fixture.path, runtime.path]
    child.standardInput = input
    child.standardOutput = output
    child.terminationHandler = { process in
      ended.yield(process.terminationStatus)
      ended.finish()
    }
    try child.run()
    if windows { WindowExercise.report("started the synthetic guest") }
    let pid = child.processIdentifier
    EnginePeer.require { $0.process == pid && EnginePeer.parent(of: pid) == getpid() }
    var failure: Error?
    do {
      var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
      guard try await lines.next() == "READY" else {
        throw ProbeError("Test guest failed to start.")
      }
      let exercise = WindowExercise()
      if windows { WindowExercise.report("connecting to the synthetic guest") }
      session.exercise = exercise
      try await session.connect(
        runtime: runtime, packages: ["local.emulatte.lime", "local.emulatte.plum"], windows: windows
      )
      try exercise.verify(runtime.appending(path: "trace.jsonl"))
      if windows { WindowExercise.report("verified the guest trace") }
    } catch {
      failure = error
    }
    try? input.fileHandleForWriting.close()
    let status = await Task.detached {
      var iterator = exits.makeAsyncIterator()
      return await iterator.next()
    }.value
    if let failure { throw failure }
    guard status == 0 else { throw ProbeError("Test guest did not shut down cleanly.") }
  }
}
