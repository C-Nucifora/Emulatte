#if os(macOS)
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

    @Test func rotatesWhileTheEngineWrites() async throws {
      let folder = try makeFolder()
      defer { try? FileManager.default.removeItem(at: folder) }
      let url = folder.appending(path: "engine.log")
      let old = folder.appending(path: "engine.1.log")
      let log = try EngineLog(folder: folder, limit: 4096)
      let output = try log.handle()
      try output.write(contentsOf: Data(repeating: 97, count: 8192))
      // The copy appears before the log is emptied.
      var waits = 0
      while try Data(contentsOf: url).count >= 4096, waits < 500 {
        try await Task.sleep(for: .milliseconds(10))
        waits += 1
      }
      #expect(try Data(contentsOf: old).count > 8192)
      // The same handle carries on at the start of the emptied file.
      try output.write(contentsOf: Data("error: after\n".utf8))
      #expect(try Data(contentsOf: url) == Data("error: after\n".utf8))
      #expect(log.lastError == "error: after")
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
