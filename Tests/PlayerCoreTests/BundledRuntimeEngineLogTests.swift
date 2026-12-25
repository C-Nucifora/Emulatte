#if os(macOS)
  import Darwin
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Engine log")
  struct BundledRuntimeEngineLogTests {
    @Test func theLastErrorLineWins() {
      let text = "error: first\n[vmm] preparing boot.img\nerror: second\n[vmm] Stop\n"
      #expect(EngineLog.lastError(in: text, cut: false) == "error: second")
      #expect(EngineLog.lastError(in: "error: gpu: no device\r\n", cut: false) == "error: gpu: no device")
    }

    @Test func onlyLinesThatStartWithErrorCount() {
      let text = "[gfxstream] error: shader\n  error: indented\nvCPU error: fault\n"
      #expect(EngineLog.lastError(in: text, cut: false) == nil)
      #expect(EngineLog.lastError(in: "", cut: false) == nil)
    }

    @Test func anEarlierRunsErrorIsNotRepeated() {
      let text = "error: yesterday\n\n\(EngineLog.marker) now ===\n[vmm] Stop\n"
      #expect(EngineLog.lastError(in: text, cut: false) == nil)
    }

    @Test func aLineCutAtTheStartOfTheSearchIsIgnored() {
      #expect(EngineLog.lastError(in: "error: half a line\nmore\n", cut: true) == nil)
      #expect(EngineLog.lastError(in: "x\nerror: whole\n", cut: true) == "error: whole")
    }

    @Test func keepsAPrivateLogAcrossStarts() throws {
      try withFolder { folder in
        let url = folder.appending(path: "engine.log")
        try write("error: first run\n", to: EngineLog(folder: folder))
        let second = try EngineLog(folder: folder)
        #expect(second.lastError == nil)
        try write("error: second run\n", to: second)
        #expect(second.lastError == "error: second run")
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("error: first run"))
        #expect(text.components(separatedBy: EngineLog.marker).count == 3)
        #expect(try mode(url) == 0o600)
      }
    }

    @Test func readsWhatAProcessSaidBeforeItExited() throws {
      try withFolder { folder in
        let log = try EngineLog(folder: folder)
        let output = try log.handle()
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", "echo starting; echo 'error: no disk' >&2; exit 1"]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 1)
        #expect(log.lastError == "error: no disk")
      }
    }

    @Test func findsAnErrorAtTheEndOfALongLog() throws {
      try withFolder { folder in
        let log = try EngineLog(folder: folder)
        let filler = String(repeating: "[vmm] line\n", count: 20_000)
        try write(filler + "error: at the end\n", to: log)
        #expect(log.lastError == "error: at the end")
      }
    }

    @Test func rotatesAFullLogOnceAtStart() throws {
      try withFolder { folder in
        let url = folder.appending(path: "engine.log")
        let old = folder.appending(path: "engine.1.log")
        try Data("older".utf8).write(to: old)
        try Data(repeating: 97, count: 4096).write(to: url)
        _ = try EngineLog(folder: folder, limit: 4096)
        #expect(try Data(contentsOf: old) == Data(repeating: 97, count: 4096))
        #expect(try String(contentsOf: url, encoding: .utf8).contains(EngineLog.marker))
        #expect(try Data(contentsOf: url).count < 200)
        #expect(try mode(url) == 0o600)
      }
    }

    /// The engine dies right when the log is full, and its reason arrives while
    /// the oldest lines are on their way to the other file.
    @Test(.timeLimit(.minutes(1))) func aLineThatArrivesDuringTheMoveSurvives() async throws {
      let folder = try makeFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let url = folder.appending(path: "engine.log")
      let old = folder.appending(path: "engine.1.log")
      let (moves, signal) = AsyncStream.makeStream(of: Void.self)
      let late = Data("error: the reason\n".utf8)
      let log = try EngineLog(folder: folder, limit: 64 << 10) {
        let file = open(url.path, O_WRONLY | O_APPEND)
        _ = late.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
        close(file)
        signal.yield()
      }
      let output = try log.handle()
      let lines = (0..<10_000).map { "[vmm] line \($0)\n" }.joined()
      try output.write(contentsOf: Data(lines.utf8))
      for await _ in moves { break }
      #expect(log.lastError == "error: the reason")

      // Both files together still hold every line.
      let first = try Data(contentsOf: old)
      while try Data(contentsOf: url).first != 0 { try await Task.sleep(for: .milliseconds(10)) }
      let rest = try Data(contentsOf: url).drop { $0 == 0 }
      let text = String(decoding: first + rest, as: UTF8.self)
      #expect(text.hasSuffix(lines + "error: the reason\n"))
      // The same handle carries on, and the space of the moved lines is free again.
      try output.write(contentsOf: Data("error: after\n".utf8))
      #expect(log.lastError == "error: after")
    }

    @Test func aTrimmedLogIsShortAgainAtTheNextStart() throws {
      try withFolder { folder in
        let url = folder.appending(path: "engine.log")
        let file = open(url.path, O_RDWR | O_CREAT, 0o600)
        #expect(ftruncate(file, 1 << 20) == 0)
        #expect(pwrite(file, "last\n", 5, 1 << 20) == 5)
        close(file)
        _ = try EngineLog(folder: folder, limit: 4096)
        #expect(try Data(contentsOf: url).count < 200)
        let old = try Data(contentsOf: folder.appending(path: "engine.1.log"))
        #expect(old == Data("last\n".utf8))
      }
    }

    @Test func refusesALinkInPlaceOfTheLog() throws {
      try withFolder { folder in
        let target = folder.appending(path: "userdata.img")
        try Data("disk".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
          at: folder.appending(path: "engine.log"), withDestinationURL: target)
        #expect(throws: PlayerError.self) { _ = try EngineLog(folder: folder) }
        #expect(try Data(contentsOf: target) == Data("disk".utf8))
      }
    }
  }

  private func write(_ text: String, to log: EngineLog) throws {
    try log.handle().write(contentsOf: Data(text.utf8))
  }

  private func mode(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
  }

  private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(
      path: "engine-log-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return folder
  }

  private func withFolder(_ body: (URL) throws -> Void) throws {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try body(folder)
  }
#endif
