#if os(macOS)
  import EngineClient
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Bundled runtime diagnostics")
  struct BundledRuntimeDiagnosticsTests {
    @Test func setupFailuresAreInTheReportEvenBeforeAnInstanceExists() async throws {
      try await withFolder { root in
        SetupDiagnostics.record(.oversizedReply(version: false, limit: 65536))
        let message = await ImageSourceModel.explain(NSError(domain: NSCocoaErrorDomain, code: 640))
        #expect(message.contains("Free up space") && !message.contains(RuntimeLabels.restartMac))
        #expect(!message.contains(NSCocoaErrorDomain))
        var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
        bundle.support = root
        bundle.reports = root
        let output = root.appending(path: "output")
        try await bundle.collect(in: output)
        let report = try text(output.appending(path: "engine.json"))
        #expect(report.contains("--features reply exceeded 65536 bytes"))
        #expect(report.contains(NSCocoaErrorDomain) && report.contains("640"))
        let other = await ImageSourceModel.explain(POSIXError(.EIO))
        #expect(other.contains(RuntimeLabels.restartMac) && !other.contains("Free up space"))
      }
    }

    @Test func connectionAndExitDetailsSurviveCollectionWithoutPrivateText() async throws {
      try await withFolder { root in
        var settings = RuntimeConfiguration()
        let id = UUID()
        settings.selection = InstanceSelection(id: id)
        let instance = InstanceStore(support: root).directory(id)
        try FileManager.default.createDirectory(at: instance, withIntermediateDirectories: true)
        let log = try EngineLog(folder: instance)
        let details = "/Users/pat/private.txt"
        log.recordConnectionFailure(EngineError.invalidCommand("invalid display number"))
        log.recordConnectionFailure(EngineError.rejected(command: "resume", reason: "device busy"))
        log.recordConnectionFailure(EngineError.rejected(command: "pause", reason: "token=private"))
        log.recordConnectionFailure(EngineError.protocolViolation(line: "unexpected reply"))
        log.recordConnectionFailure(EngineError.protocolViolation(line: "bad\nerror: injected"))
        log.recordConnectionFailure(EngineError.noReply(command: "output-gain 0.35"))
        EngineLog.recordWindowFailure(
          EngineError.rejected(command: "display 1 off", reason: "display busy"), in: root)
        #expect(DiagnosticsBundle.windowFailure(in: root) == "Request rejected (display): display busy")
        log.recordConnectionFailure(EngineError.invalidCommand(details))
        log.recordConnectionFailure(EngineError.rejected(command: details, reason: details))
        log.recordConnectionFailure(EngineError.rejected(command: "resume", reason: details))
        log.recordConnectionFailure(EngineError.protocolViolation(line: details))
        log.recordConnectionFailure(EngineError.transport(code: 32))
        log.recordConnectionFailure(GuestError.unavailable)
        log.recordUpdateMismatch()
        log.recordExit(70)
        log.recordExit(97)
        #expect(log.lastError == nil)
        var bundle = DiagnosticsBundle(settings: settings)
        bundle.runtime = root
        bundle.support = root
        bundle.reports = root
        let output = root.appending(path: "output")
        try await bundle.collect(in: output)
        #expect(try text(output.appending(path: "engine.json")).contains("display busy"))
        for folder in [instance, output] {
          let saved = try text(folder.appending(path: EngineLog.name))
          for privateText in [details, "token=private", "injected", "0.35"] {
            #expect(!saved.contains(privateText))
          }
          for cause in [
            "Invalid command: invalid display number", "Request rejected (resume): device busy",
            "Unexpected protocol line: unexpected reply", "Reply timed out (output-gain)", "errno 32",
            "Guest service unavailable on port 5701", "Guest fingerprint differs",
            "Exit status 70 (virtual CPU failure)", "Exit status 97",
          ] {
            #expect(saved.contains(cause))
          }
        }
      }
    }

    @Test func readsTheBuiltInEngineNoticeFromResources() async throws {
      try await withFolder { root in
        let app = root.appending(path: "Emulatte.app", directoryHint: .isDirectory)
        for folder in ["Helpers", "Resources/Renderer", "Resources/Licenses/Engine/avo"] {
          try FileManager.default.createDirectory(
            at: app.appending(path: "Contents/\(folder)"), withIntermediateDirectories: true)
        }
        try Data("stand-in".utf8).write(to: app.appending(path: "Contents/Helpers/avo-vmm"))
        let pin = String(repeating: "c", count: 40)
        try Data("[nizwar/avo at \(pin)]".utf8).write(
          to: app.appending(path: "Contents/Resources/Licenses/Engine/avo/README.md"))

        var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
        bundle.support = root
        bundle.reports = root
        let bundled = try #require(BundledRuntime(app: app))
        bundle.bundled = bundled
        let output = root.appending(path: "output")
        try await bundle.collect(in: output)
        let engine = try text(output.appending(path: "engine.json"))
        #expect(engine.contains("avo-vmm source revision \(pin)"))
        #expect(engine.contains("gfxstream"))
        #expect(try text(output.appending(path: "session.json")).contains("gfxstream"))
      }
    }

    // Lines in the formats the pinned engine prints.
    @Test func theEngineLogGoesThroughTheSharedRedaction() async throws {
      let survives = [
        "\(EngineLog.marker) 2026-12-24T11:00:00Z ===",
        "[vmm] avo-vmm 0.1.0 release",
        "[vmm] partition super                at     2048 MiB,  8388608 KiB",
        "[vmm] partition vbmeta_system_a      at       64 MiB,       64 KiB",
        "[vmm] network: refused TCP to the Mac's loopback port 5432 (--allow-host-loopback allows it)",
        "[vmm] disk: no room for a write (No space left on device (os error 28)); Android's I/O waits until there is",
        "error: vsock: Address already in use (os error 48)",
        "error: gpu: no Vulkan device",
        "[vmm] preparing super.img",
        "[vmm] preparing userdata.img",
        "error: kernel.log: Permission denied (os error 13)",
      ]
      // Other names with dots read as an app's package name, and a line with a path
      // is left out whole.
      let lost = [
        "[vmm] preparing org.example.img",
        "error: /var/folders/ab/cd/T/ap.x1Y2z3/control.sock: Address already in use (os error 48)",
        "error: /Users/pat/Library/Application Support/Emulatte/Instances/6F9619FF: No space left on device (os error 28)",
        "[gpu] shader cache /Users/pat/Library/Caches/org.local.emulatte/GPU/1 (12 MiB)",
      ]
      try await withFolder { root in
        var settings = RuntimeConfiguration()
        settings.selection = InstanceSelection(id: UUID())
        let selection = try #require(settings.selection)
        let instance = InstanceStore(support: root).directory(selection.id)
        try FileManager.default.createDirectory(at: instance, withIntermediateDirectories: true)
        try Data((lost + survives + lost).joined(separator: "\n").utf8).write(
          to: instance.appending(path: EngineLog.name))

        var bundle = DiagnosticsBundle(settings: settings)
        bundle.support = root
        bundle.reports = root
        let output = root.appending(path: "output")
        try await bundle.collect(in: output)
        let kept = try text(output.appending(path: EngineLog.name))
        #expect(kept.split(separator: "\n").map(String.init) == survives)
      }
    }
  }

  private func text(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
  }

  private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(
      path: "bundled-diag-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
  }
#endif
