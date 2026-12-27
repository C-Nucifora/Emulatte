import Darwin
import EngineClient
import Foundation
import ImageStore
import Testing

@testable import PlayerCore

@Suite(.timeLimit(.minutes(1)))
struct DiagnosticsBundleTests {
  /// The app's own limit. 16 MiB cross in about 20 ms, even on one processor, so
  /// this only ends a test that is broken.
  private static let patience = LinkLimits.reportTransfer

  @Test func redaction() {
    let input = """
      boot /Users/pat/engine by PAT and Pat Smith
      aUtHoRiZaTiOn: Basic abc
      access_token=abc
      {"token":"abc"}
      https://someone:abc@host/path
      Clipboard text abc
      notification: abc
      --shared-dir /tmp/abc
      /data/user/0/abc
      net.example.reader
      ready
      """
    let result = DiagnosticsBundle.redact(
      input, home: "/Users/pat", user: "pat", fullName: "Pat Smith")
    #expect(result == "boot ~/engine by ~ and ~\nready")
    let optedIn = DiagnosticsBundle.redact(input, includeApps: true)
    #expect(optedIn.contains("net.example.reader"))
    #expect(!optedIn.contains("abc"))
    let path = "opened \(NSHomeDirectory())/Documents/private"
    #expect(DiagnosticsBundle.redact(path, includeApps: true, excludePaths: true).isEmpty)
  }

  @Test func aRefusalKeepsItsPartitionAndWord() {
    func redact(_ line: String) -> String {
      DiagnosticsBundle.redact(line, home: "/Users/pat", user: "pat", computer: [], excludePaths: true)
    }
    let words = [
      "no-key", "missing", "malformed", "unsigned", "key", "signature", "flags", "hash", "rollback",
    ]
    for word in words {
      let head = "error: verified boot: vbmeta_system: \(word): "
      #expect(redact(head + "/var/folders/ab/T/key: No such file") == head + "<details removed>")
      #expect(redact(head + "/Users/pat/My Images/boot.img: gone") == head + "<details removed>")
      #expect(redact(head + "net.example.reader") == head + "<details removed>")
      #expect(redact(head + "it is not what was signed") == head + "it is not what was signed")
    }
    #expect(redact("error: gpu: /Users/pat/renderer") == "error: gpu: <details removed>")
    let damaged = "error: verified boot: vbmeta: rollback: avb.rollback: it is damaged"
    #expect(redact(damaged) == damaged)
    let verity = "reboot: Restarting system with command 'dm-verity device corrupted'"
    #expect(redact(verity) == verity)
    // Only the engine's own form is kept, and only its own file names.
    for line in [
      "error: verified boot: /Users/pat/x: key: detail", "logcat: error: verified boot: x: key: /tmp/a",
      "opened com.super.img", "opened super.img.example", "opened /tmp/super.img",
      "error: /Users/pat/other: its disks",
    ] {
      #expect(redact(line).isEmpty, "\(line)")
    }
  }

  @Test func theEnginesReasonReachesTheArchive() async throws {
    try await withTemporaryFolder { root in
      var settings = RuntimeConfiguration()
      settings.selection = InstanceSelection(id: UUID())
      let instance = InstanceStore(support: root).directory(try #require(settings.selection).id)
      try FileManager.default.createDirectory(at: instance, withIntermediateDirectories: true)
      let state = "its disks were made in the orange boot state, and this start is green"
      let log = """
        error: \(instance.path): \(state)
        error: \(instance.path): bootconfig.txt: stream did not contain valid UTF-8
        error: \(instance.path): \(root.path)/private: gone
        opened \(instance.path)/private
        error: verified boot: boot: missing: \(instance.path)/Images/boot.img: gone
        """
      try Data(log.utf8).write(to: instance.appending(path: "engine.log"))
      var bundle = DiagnosticsBundle(settings: settings)
      bundle.support = root
      let folder = root.appending(path: "diagnostics")
      try await bundle.collect(in: folder)
      #expect(
        try contents(folder, "engine.log") == """
          error: <instance>: \(state)
          error: <instance>: bootconfig.txt: stream did not contain valid UTF-8
          error: <instance>: <details removed>
          error: verified boot: boot: missing: <details removed>
          """)
    }
  }

  @Test func onlyTheSelectedInstancesReportedDiskSizeGoesIntoDiagnostics() async throws {
    try await withTemporaryFolder { root in
      let record = InstanceRecord(name: "Old disk")
      let snapshot = InstanceSnapshot(
        folder: InstanceStore(support: root).directory(record.id), record: record,
        state: try InstanceState(line: InstanceStateTests.confirmed()), engine: [], developerEngine: false)
      var settings = RuntimeConfiguration()
      settings.storageGB = 32
      for (index, id) in [record.id, UUID(), record.id].enumerated() {
        settings.selection = InstanceSelection(id: id)
        var bundle = DiagnosticsBundle(settings: settings, snapshot: index == 2 ? nil : snapshot)
        bundle.support = root
        let folder = root.appending(path: "report-\(index)")
        try await bundle.collect(in: folder)
        let data = try Data(contentsOf: folder.appending(path: "engine.json"))
        let engine = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if index == 0 {
          #expect(engine["data-size"] as? Int64 == 68_719_476_736)
        } else {
          #expect(engine["data-size"] == nil)
        }
        #expect(try !contents(folder, "runtime.json").contains("storageGB"))
      }
    }
  }

  @Test func diagnosticsKeepTheStorageChoiceUntilTheFirstStart() async throws {
    try await withTemporaryFolder { root in
      let record = InstanceRecord(name: "Downloaded")
      let snapshot = InstanceSnapshot(
        folder: InstanceStore(support: root).directory(record.id), record: record,
        state: try InstanceState(line: "state=none"), engine: [], developerEngine: false)
      var settings = RuntimeConfiguration()
      settings.storageGB = 32
      let fresh = DiagnosticsBundle(settings: settings)
      settings.selection = InstanceSelection(id: record.id)
      let downloaded = DiagnosticsBundle(settings: settings, snapshot: snapshot)
      let checking = DiagnosticsBundle(settings: settings, disk: .checking)
      let starting = DiagnosticsBundle(settings: settings, disk: .preparing)
      let unreadable = DiagnosticsBundle(settings: settings, disk: .unavailable)
      settings.selection = InstanceSelection(id: UUID())
      let changed = DiagnosticsBundle(settings: settings, snapshot: snapshot)
      settings.mode = .attach
      let attached = DiagnosticsBundle(settings: settings, disk: .new)
      let reports = [fresh, downloaded, checking, starting, unreadable, changed, attached]
      for (index, report) in reports.enumerated() {
        var bundle = report
        bundle.support = root
        bundle.filesOnly = true
        let folder = root.appending(path: "report-\(index)")
        try await bundle.collect(in: folder)
        let data = try Data(contentsOf: folder.appending(path: "runtime.json"))
        let runtime = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if index < 2 {
          #expect(runtime["storageGB"] as? Int == 32)
        } else {
          #expect(runtime["storageGB"] == nil)
        }
        let info = try Data(contentsOf: folder.appending(path: "engine.json"))
        let engine = try #require(JSONSerialization.jsonObject(with: info) as? [String: Any])
        #expect(engine["data-size"] == nil)
      }
    }
  }

  @Test(arguments: ["[", #"{"a":"#])
  func deepDiagnosticsAreSkipped(_ opening: String) async throws {
    try await withTemporaryFolder { root in
      var settings = RuntimeConfiguration()
      let id = UUID()
      settings.selection = InstanceSelection(id: id)
      let instance = InstanceStore(support: root).directory(id)
      try FileManager.default.createDirectory(at: instance, withIntermediateDirectories: true)
      let data = Data(String(repeating: opening, count: 513).utf8)
      try data.write(to: instance.appending(path: "EngineExit.json"))
      try data.write(to: root.appending(path: "Emulatte-2026.ips"))
      var bundle = DiagnosticsBundle(settings: settings)
      bundle.support = root
      bundle.reports = root
      bundle.includeCrashes = true
      let folder = root.appending(path: "diagnostics")
      try await bundle.collect(in: folder)
      let engine = try contents(folder, "engine.json")
      #expect(!engine.contains("lastExit"))
      let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      #expect(!names.contains { $0.hasSuffix(".txt") })
    }
  }

  @Test func aReportThatIsTooLongOrTooDeepIsRefused() async throws {
    try await withTemporaryFolder { root in
      let limit = DiagnosticsBundle.EngineReport.maximumBytes
      func read(_ text: String, paddedTo size: Int) async throws -> DiagnosticsBundle.EngineReport {
        let (app, command) = try OwnedDescriptor.socketPair()
        var bytes = Array(text.utf8)
        bytes += [UInt8](repeating: 0x20, count: max(0, size - bytes.count))
        // The reader may leave early, so this can fail.
        Thread.detachNewThread { [bytes] in
          try? app.write(bytes, within: Self.patience)
          app.close()
        }
        return try await onOwnThread { try .init(from: command, within: Self.patience) }
      }
      let reply = try await read(#"{"stats":"a"}"#, paddedTo: limit)
      #expect(reply.stats == "a")
      typealias Problem = DiagnosticsBundle.EngineReport.Problem
      await #expect(throws: Problem.tooLarge) { try await read(#"{"stats":"a"}"#, paddedTo: limit + 1) }
      let deep = String(repeating: "[", count: 65) + String(repeating: "]", count: 65)
      await #expect(throws: Problem.tooDeep) { try await read(#"{"other":"# + deep + "}", paddedTo: 0) }
      await #expect(throws: Problem.unreadable) { try await read(#"{"stats":"#, paddedTo: 0) }
      await #expect(throws: Problem.noAnswer) { try await read("", paddedTo: 0) }
      // A live app that stops halfway.
      let (app, command) = try OwnedDescriptor.socketPair()
      await #expect(throws: Problem.tooSlow) {
        try await onOwnThread {
          try app.write([0x7b], within: Self.patience)
          return try DiagnosticsBundle.EngineReport(from: command, within: .milliseconds(50))
        }
      }
      for problem in [Problem.tooLarge, .tooDeep] {
        var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
        bundle.support = root
        bundle.reportProblem = problem
        let folder = root.appending(path: "\(problem)")
        try await bundle.collect(in: folder)
        let manifest = try contents(folder, "manifest.json")
        #expect(manifest.contains(problem.rawValue))
        #expect(!manifest.contains("Control socket unavailable"))
      }
    }
  }

  @Test func aReportFromTheAppStandsInForTheEngine() async throws {
    try await withTemporaryFolder { root in
      var report = DiagnosticsBundle.EngineReport()
      report.stats = "cpu0.mmio=7 disk.flushes=3 disk.flush_us=0 disk.syncs=0 net.tcp=0 net.udp=0"
      report.control = .init(phase: "Paused", displays: [2: "640x480"], gpu: "gfxstream")
      report.apps = [GuestApp(package: "com.example.notes", activity: ".Main", label: "Notes")]
      report.isolatesWindows = false
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.support = root
      bundle.includeApps = true
      // As it arrives from the other process.
      let (app, command) = try OwnedDescriptor.socketPair()
      let message = try Array(JSONEncoder().encode(report))
      Thread.detachNewThread {
        try? app.write(message, within: Self.patience)
        app.close()
      }
      bundle.report = try await onOwnThread { try .init(from: command, within: Self.patience) }
      let folder = root.appending(path: "report")
      try await bundle.collect(in: folder)
      let session = try contents(folder, "session.json")
      #expect(session.contains("640x480") && session.contains("Paused"))
      let stats = try contents(folder, "stats.json")
      #expect(stats.contains("3"))
      let packages = try contents(folder, "packages.json")
      #expect(packages.contains("com.example.notes"))
      let manifest = try contents(folder, "manifest.json")
      #expect(manifest.contains("own display"))
      #expect(!manifest.contains("Control socket unavailable"))
    }
  }

  @Test func engineExitSurvivesAnotherStart() async throws {
    try await withTemporaryFolder { root in
      var settings = RuntimeConfiguration()
      let id = UUID()
      settings.selection = InstanceSelection(id: id)
      let instance = InstanceStore(support: root).directory(id)
      try FileManager.default.createDirectory(at: instance, withIntermediateDirectories: true)
      let reason = "error: verified boot: boot: missing: \(root.path)/personal"
      DiagnosticsBundle.EngineExit(status: 78, lastError: reason, instance: instance).save(in: instance)
      #expect(try !contents(instance, "EngineExit.json").contains(root.path))
      var bundle = DiagnosticsBundle(settings: settings)
      bundle.support = root
      let first = root.appending(path: "first")
      try await bundle.collect(in: first)
      let report = try contents(first, "engine.json")
      #expect(report.contains("verified boot: boot: missing: <details removed>"))
      #expect(!report.contains(root.path))
      #expect(!report.contains("currentError"))
      let log = "error: previous\n\(EngineLog.marker) now ===\nerror: gpu: no device\n"
      try Data(log.utf8).write(to: instance.appending(path: EngineLog.name))
      bundle.runtime = root
      let next = root.appending(path: "next")
      try await bundle.collect(in: next)
      struct Report: Decodable {
        let lastExit: DiagnosticsBundle.EngineExit
        let currentError: String
      }
      let data = try Data(contentsOf: next.appending(path: "engine.json"))
      let engine = try JSONDecoder().decode(Report.self, from: data)
      #expect(engine.lastExit.status == 78)
      #expect(engine.currentError == "error: gpu: no device")
      DiagnosticsBundle.EngineExit(status: 77, lastError: nil, instance: instance).save(in: instance)
      #expect(try !contents(instance, "EngineExit.json").contains("missing"))
    }
  }

  @Test func androidLogIsFilteredOnceBeforeSaving() async throws {
    try await withTemporaryFolder { root in
      let middle = String(repeating: "frame delivered\n", count: 300)
      let input = """
        2026-01-01T00:00:00Z system 12 34 W Test: café 192.0.2.3
        Account {name=private}
        Intent {act=VIEW dat=private}
        phone_number=private
        sessionId=private
        Authorization: private
        /data/user/0/private
        net.example.private
        \(middle)last line

        """
      let data = Data(input.utf8)
      let split = try #require(data.firstIndex(of: 0xc3)) + 1
      try await withGuest(
        in: root,
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "diagnostics.log"])
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.writeFrame(data.prefix(split))
          try guest.writeFrame(data.dropFirst(split))
          try guest.writeFrame(Data())
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.waitForClose()
        },
        test: { _ in
          var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
          bundle.runtime = root
          let snapshot = await bundle.collectingAndroidLog()
          let preview = try #require(snapshot.androidLog)
          let expected = "2026-01-01T00:00:00Z system 12 34 W Test: café <address>\n\(middle)last line"
          #expect(String(decoding: preview, as: UTF8.self) == expected)
          let folder = root.appending(path: "preview")
          try await snapshot.collect(in: folder)
          #expect(try Data(contentsOf: folder.appending(path: "android.log")) == preview)
          let manifest = try JSONDecoder().decode(
            Manifest.self, from: Data(contentsOf: folder.appending(path: "manifest.json")))
          #expect(manifest.files["android.log"] == preview.count)
          #expect(manifest.omitted.contains(DiagnosticsBundle.androidLogNotice))
        })
    }
  }

  @Test(arguments: ["old", "locked", "unfinished", "oversized", "excess", "refused", "log_cooldown", "unknown"])
  func unavailableLogDoesNotPreventCollection(_ failure: String) async throws {
    try await withTemporaryFolder { root in
      try await withGuest(
        in: root,
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "diagnostics.log"])
          if failure == "old" {
            try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
          } else if failure == "log_cooldown" || failure == "unknown" {
            try guest.reply("""
              {"v":1,"ok":false,"code":"\(failure)","error":"Wait one minute after a completed Android log request or six minutes after an interrupted one."}
              """)
          } else if failure == "locked" {
            try guest.reply(#"{"v":1,"ok":false,"code":"locked","error":"Unlock Android"}"#)
          } else {
            try guest.reply(#"{"v":1,"ok":true}"#)
            if failure == "oversized" {
              try guest.write(Data([0, 0, 128, 1]))
            } else if failure == "excess" {
              for _ in 0..<16 { try guest.writeFrame(Data(count: 32 * 1024)) }
              try guest.write(Data([0, 0, 0, 1]))
            } else {
              try guest.writeFrame(Data("partial\n".utf8))
              if failure == "unfinished" { return }
              try guest.writeFrame(Data())
              try guest.reply(#"{"v":1,"ok":false,"error":"Lock changed"}"#)
            }
          }
          try guest.waitForClose()
        },
        test: { _ in
          var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
          bundle.runtime = root
          let snapshot = await bundle.collectingAndroidLog()
          #expect(snapshot.androidLog == nil)
          let advice = snapshot.androidLogUnavailable
          #expect(advice.contains("You can still save the other diagnostics."))
          #expect(advice.contains("one minute") == (failure == "log_cooldown"))
          #expect(advice.contains("six minutes") == (failure == "log_cooldown"))
          #expect(!advice.contains("Wait one minute after a completed"))
          let folder = root.appending(path: "without-log")
          try await snapshot.collect(in: folder)
          #expect(try contents(folder, "manifest.json").contains("Android log unavailable"))
          #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "android.log").path))
        })
    }
  }

  @Test func androidLogDeadlineClosesASilentConnection() async throws {
    try await withTemporaryFolder { root in
      let (started, signal) = AsyncStream<Void>.makeStream()
      try await withGuest(
        in: root,
        script: { guest in
          defer { signal.finish() }
          try guest.expectRequest(["v": 1, "op": "diagnostics.log"])
          signal.yield(())
          try guest.waitForClose()
        },
        test: { _ in
          var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
          bundle.runtime = root
          bundle.wait = { timeout in
            #expect(timeout == .seconds(60))
            for await _ in started { break }
          }
          let snapshot = await bundle.collectingAndroidLog()
          #expect(snapshot.androidLog == nil)
        })
    }
  }

  @Test func redactsNetworkAddresses() {
    let input = """
      lease 192.168.1.20 from 10.0.2.2:53
      route fe80::1c2b:3dff:fe4e:5f60 via 2001:db8:1:2:3:4:5:6
      peer ::ffff:10.0.0.1 ether 3c:22:fb:12:34:56
      """
    #expect(
      DiagnosticsBundle.redact(input, includeApps: true) == """
        lease <address> from <address>:53
        route <address> via <address>
        peer ::ffff:<address> ether <address>
        """)
    let kept = "12-24 10:31:31.123 kernel 6.18.32 at 0000:00:01.0 std::add a::b::c"
    #expect(DiagnosticsBundle.redact(kept, includeApps: true) == kept)
  }

  @Test func redactsTheComputerName() throws {
    func redact(_ text: String) -> String {
      DiagnosticsBundle.redact(
        text, home: "/Users/pat", user: "pat", fullName: "", computer: ["Studio of Sam", "Studio-of-Sam", "Mac"],
        includeApps: true)
    }
    #expect(redact("Studio of Sam is studio-of-sam.local") == "~ is ~.local")
    #expect(redact("Mac15,6 machine Mac") == "Mac15,6 machine ~")
    // The names this Mac reports are the default.
    let name = try #require(Foundation.Host.current().localizedName)
    let result = DiagnosticsBundle.redact("named \(name) here", user: "", fullName: "", includeApps: true)
    #expect(!result.contains(name))
  }

  @Test func shortNamesAreNotCutOutOfOtherWords() {
    func redact(_ text: String) -> String {
      DiagnosticsBundle.redact(text, home: "", user: "pat", fullName: "Jose\u{301} Pat", computer: [])
    }
    // "com~ible" would tell a reader what the name is.
    #expect(redact("compatible patch") == "compatible patch")
    #expect(redact("Pat's, pats, pat_1 and José Pat") == "~'s, ~s, ~_1 and ~")
  }

  @Test func dropsIdentifiersPathsAndWebAddresses() {
    let lines = [
      "serial=ABC", "Serial: ABC", "displayUUID: ABC", "IOPlatformUUID ABC",
      "serial number ABC", "IOPlatformSerialNumber ABC", "androidboot.serialno=ABC", "Hardware UUID: ABC",
      "imei 490154203237518", "android_id 9774d56d682e549c", "associated SSID \"Home\"", "Cookie: sid=1",
      "GET https://bank.example/login?acct=42", "args --dir,/private/var/folders/ab/T", "open </opt/project>",
    ]
    for line in lines {
      #expect(DiagnosticsBundle.redact(line, includeApps: true, excludePaths: true).isEmpty, "\(line)")
    }
    for line in ["class Lcom/example/bank/Main; not found", "task 1com.bank died"] {
      #expect(DiagnosticsBundle.redact(line, excludePaths: true).isEmpty, "\(line)")
    }
    let kept = "read/write ok, 5 MB/s, n/a, serial console on"
    #expect(DiagnosticsBundle.redact(kept, computer: [], excludePaths: true) == kept)
  }

  @Test func keepsOnlyTheMacModelName() {
    #expect(DiagnosticsBundle.modelName("Mac16,1") == "Mac16,1")
    #expect(DiagnosticsBundle.modelName("MacBookPro18,3 serial ABC") == "MacBookPro18,3")
    #expect(DiagnosticsBundle.modelName("Mac16,1-ABC") == "Unknown")
    #expect(DiagnosticsBundle.modelName("unrecognized hardware") == "Unknown")
  }

  @Test(arguments: [false, true])
  func archiveOmitsStableIdentifiers(_ includeApps: Bool) async throws {
    try await withTemporaryFolder { root in
      var settings = RuntimeConfiguration()
      settings.executable = root.appending(path: "custom-engine")
      settings.images = root.appending(path: "personal-images")
      settings.renderer = root.appending(path: "personal-renderer")
      let selection = InstanceSelection(id: UUID())
      settings.selection = selection
      let instance = InstanceStore(support: root).directory(selection.id)
      try FileManager.default.createDirectory(at: instance, withIntermediateDirectories: true)
      let screen = UUID().uuidString
      let log = """
        restored \(screen.lowercased())
        attached \(screen.replacingOccurrences(of: "-", with: ""))
        error: \(instance.path): disk \(selection.id)
        serial=TESTSERIAL
        """
      try Data(log.utf8).write(to: instance.appending(path: "engine.log"))
      var bundle = DiagnosticsBundle(settings: settings)
      bundle.runtime = root.appending(path: "personal-runtime")
      bundle.support = root
      bundle.includeApps = includeApps
      bundle.apps = []
      bundle.displays = [.init(width: 1920, height: 1080, scale: 2, maximumHz: 60)]
      let folder = root.appending(path: "report")
      try await bundle.collect(in: folder)
      for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
        let text = try contents(folder, file).lowercased()
        for value in [
          selection.id.uuidString, screen, screen.replacingOccurrences(of: "-", with: ""),
          "custom-engine", "personal-images", "personal-renderer", "personal-runtime", "TESTSERIAL",
        ] {
          #expect(!text.contains(value.lowercased()), "\(file) includes \(value)")
        }
      }
      #expect(try contents(folder, "engine.json").contains("<instance>"))
      #expect(try contents(folder, "engine.log").contains("restored <id>"))
      #expect(try contents(folder, "host.json").contains("1920"))
    }
  }

  private struct Manifest: Decodable {
    let files: [String: Int]
    let logTailBytes: Int
    let omitted: [String]
  }

  private func contents(_ folder: URL, _ file: String) throws -> String {
    try String(contentsOf: folder.appending(path: file), encoding: .utf8)
  }

  private func extract(_ zip: URL, to folder: URL) throws {
    let unzip = Process()
    unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    unzip.arguments = ["-q", zip.path, "-d", folder.path]
    try unzip.run()
    unzip.waitUntilExit()
    try #require(unzip.terminationStatus == 0)
  }

  @Test func offlineArchive() async throws {
    try await withTemporaryFolder { root in
      let files = FileManager.default
      var settings = RuntimeConfiguration()
      settings.images = root.appending(path: "unrelated/Images")
      settings.executable = root.appending(path: "bin/avo-vmm-dev")
      settings.selection = InstanceSelection(id: UUID())
      let selection = try #require(settings.selection)
      let instance = InstanceStore(support: root).directory(selection.id)
      try files.createDirectory(at: instance, withIntermediateDirectories: true)
      let hash = String(repeating: "a", count: 64)
      let notices = root.appending(path: "bin/licenses-dev/avo")
      try files.createDirectory(at: notices, withIntermediateDirectories: true)
      let pin = String(repeating: "b", count: 40)
      try Data("[nizwar/avo at \(pin)]".utf8).write(to: notices.appending(path: "README.md"))
      // Only the space return setting goes into runtime.json.
      var record = InstanceRecord(id: selection.id, name: "private name")
      record.release = InstanceRecord.Release(
        version: "2026.12.1", sequence: 42, identity: hash,
        android: AndroidFacts(
          avbKeySha256: hash, fingerprint: "emulatte/player/player_arm64:17/TEST/1:user/release-keys",
          rollbackIndex: 7, securityPatch: .init(system: "2026-12-05", vendor: "2026-12-05", boot: "2026-12-05")))
      record.wentBack = .init(identity: "previous-update", version: "43", date: .now, automatic: true)
      var features = InstanceFeatures()
      features.returnFreeSpace = true
      features.allowLocalNetwork = true
      try record.set(features, for: "features")
      try record.set(["private"], for: "other")
      try record.write(in: instance)
      let disk = instance.appending(path: "userdata.img")
      try Data("private".utf8).write(to: disk)
      try files.createSymbolicLink(at: instance.appending(path: "console.log"), withDestinationURL: disk)
      let size = DiagnosticsBundle.logBytes
      var bytes = Data("Authorization: ".utf8) + Data(repeating: 97, count: size)
      let marker = "link" + UUID().uuidString.prefix(8)
      bytes.append(Data("""

        https://example.org/\(marker)
        https://example.org/?key=\(marker)
        myapp://invite/#\(marker)
        {"op":"links.open","url":"https:\\/\\/example.org\\/\(marker)"}
        last complete line

        """.utf8))
      try bytes.write(to: instance.appending(path: "kernel.log"))
      try Data("continuous log".utf8).write(to: instance.appending(path: "logcat.log"))
      try Data("rotated\nnet.example.reader".utf8).write(to: instance.appending(path: "logcat.1.log"))

      var bundle = DiagnosticsBundle(settings: settings)
      bundle.support = root
      bundle.apps = [GuestApp(package: "net.example.reader", activity: "Main", label: "private")]
      let archive = root.appending(path: "output.zip")
      bundle.includeApps = true
      try await bundle.save(to: archive)
      let optIn = root.appending(path: "opt-in")
      try extract(archive, to: optIn)
      for file in try files.contentsOfDirectory(atPath: optIn.path) {
        let leaked = try contents(optIn, file).contains(marker)
        #expect(!leaked)
      }
      // A new file needs a matching explanation on the diagnostics sheet.
      let described: Set<String> = [
        "host.json", "runtime.json", "engine.json", "session.json", "manifest.json",
        "kernel.log", "release.json",
      ]
      #expect(try Set(files.contentsOfDirectory(atPath: optIn.path)) == described.union(["packages.json"]))
      #expect(try contents(optIn, "packages.json").contains("net.example.reader"))

      bundle.includeApps = false
      try await bundle.save(to: archive)
      let folder = root.appending(path: "default")
      try extract(archive, to: folder)
      let manifest = try JSONDecoder().decode(
        Manifest.self, from: Data(contentsOf: folder.appending(path: "manifest.json")))
      let names = try files.contentsOfDirectory(atPath: folder.path)
      #expect(Set(names) == described)
      #expect(Set(names) == Set(manifest.files.keys))
      #expect(manifest.omitted.contains(DiagnosticsBundle.releaseNotice))
      for phrase in ["release IDs", "sequence numbers", "build fingerprints", "signing key hashes",
        "security patch dates", "rollback indexes", "went back"] {
        #expect(DiagnosticsBundle.releaseNotice.contains(phrase))
      }
      #expect(manifest.logTailBytes == size)
      let omissions = manifest.omitted.joined(separator: "\n")
      #expect(omissions.contains("Android log not requested"))
      #expect(omissions.contains("continuous logs in the instance folder"))
      #expect(omissions.contains("logcat.log and logcat.1.log"))
      #expect(omissions.contains("private app data"))
      #expect(omissions.contains("tick the box and approve Android's prompt"))
      #expect(omissions.contains("Crash reports"))
      #expect(omissions.contains("name apps, websites or files are left out"))
      #expect(!names.contains("packages.json"))
      #expect(!names.contains("console.log"))
      #expect(!names.contains("userdata.img"))
      for name in names {
        let text = try contents(folder, name)
        let leaked = text.contains(marker)
        #expect(!leaked)
        #expect(text.utf8.count == manifest.files[name])
        #expect(!text.contains("net.example.reader"))
        #expect(!text.contains(root.path))
        #expect(!text.contains("unrelated"))
      }
      #expect(try contents(folder, "kernel.log") == "last complete line")
      #expect(!names.contains("logcat.log"))
      #expect(!names.contains("logcat.1.log"))
      #expect(!names.contains("android.log"))
      #expect(try contents(folder, "engine.json").contains("developer"))
      #expect(try contents(folder, "engine.json").contains(pin))
      #expect(try contents(folder, "engine.json").contains("--data-size-gib"))
      let runtime = try contents(folder, "runtime.json")
      let configuration = try #require(JSONSerialization.jsonObject(with: Data(runtime.utf8)) as? [String: Any])
      #expect(configuration["returnFreeSpace"] as? Bool == true)
      #expect(!runtime.contains("allowLocalNetwork"))
      #expect(!runtime.contains("private"))
      let release = try contents(folder, "release.json")
      #expect(release.contains(hash))
      #expect(release.contains("42"))
      #expect(release.contains("previous-update"))
      #expect(release.contains("2026-12-05"))
      #expect(!release.contains("private"))
    }
  }

  @Test func keepsAnExistingFileUnlessToldToReplaceIt() async throws {
    try await withTemporaryFolder { root in
      let files = FileManager.default
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.support = root
      let output = root.appending(path: "output.zip")
      func mode() throws -> Int {
        let attributes = try files.attributesOfItem(atPath: output.path)
        return try #require(attributes[.posixPermissions] as? Int)
      }
      try await bundle.save(to: output, replacing: false)
      #expect(try mode() == 0o600)
      try extract(output, to: root.appending(path: "first"))

      try Data("mine".utf8).write(to: output)
      try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: output.path)
      let error = await #expect(throws: PlayerError.self) {
        try await bundle.save(to: output, replacing: false)
      }
      #expect(error?.localizedDescription.contains("output.zip already exists") == true)
      #expect(try Data(contentsOf: output) == Data("mine".utf8))
      #expect(try mode() == 0o644)

      let link = root.appending(path: "link.zip")
      try files.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "nowhere"))
      await #expect(throws: PlayerError.self) { try await bundle.save(to: link, replacing: false) }

      try await bundle.save(to: output)
      #expect(try mode() == 0o600)
      try extract(output, to: root.appending(path: "second"))
    }
  }

  @Test func missingLogsAndCrashOptIn() async throws {
    try await withTemporaryFolder { root in
      let uuid = UUID().uuidString
      let report = """
        {"app_name":"private"}
        {"exception":{"type":"EXC_BAD_ACCESS"},"procPath":"private","threads":[
          {"triggered":true,"frames":[{"imageIndex":0,"imageOffset":44,"symbol":"render"},
            {"imageIndex":1,"imageOffset":45,"symbol":"net.example.reader"},
            {"imageIndex":3,"imageOffset":46}]}
        ],"usedImages":[
          {"name":"PlayerLauncher","path":"/Users/private/PlayerLauncher","uuid":"\(uuid)","source":"P"},
          {"name":"libnotify.dylib","path":"/usr/lib/libnotify.dylib","uuid":"private"},
          {"name":"unused.dylib","path":"/opt/private/unused.dylib","uuid":"\(uuid)"},
          {"path":"/opt/private/\(NSUserName())/plugin.dylib","uuid":"\(uuid)"}
        ]}
        """
      try Data(report.utf8).write(to: root.appending(path: "PlayerLauncher-2026.ips"))
      for name in ["Emulatte", "avo-vmm", "EmulatteOther"] {
        let text = "Path: private\nException Type: EXC_CRASH\nThread 0 net.example.reader"
        try Data(text.utf8).write(to: root.appending(path: "\(name)_2026.crash"))
      }
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.reports = root
      let folder = root.appending(path: "default")
      try await bundle.collect(in: folder)
      let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      let expected = ["manifest.json", "session.json", "engine.json", "host.json", "runtime.json"]
      #expect(names.sorted() == expected.sorted())
      #expect(try contents(folder, "manifest.json").contains("kernel.log"))

      bundle.includeCrashes = true
      let optedIn = root.appending(path: "opt-in")
      try await bundle.collect(in: optedIn)
      let reports = try FileManager.default.contentsOfDirectory(atPath: optedIn.path)
        .filter { $0.hasSuffix(".txt") }
      #expect(reports.count == 3)
      let summary = try reports.map { try contents(optedIn, $0) }.joined()
      #expect(summary.contains("EXC_BAD_ACCESS"))
      #expect(summary.contains("render"))
      #expect(summary.contains("Image 1 + 45"))
      #expect(summary.contains("Image 0 is PlayerLauncher \(uuid)"))
      #expect(summary.contains("Image 1 is libnotify.dylib no UUID"))
      #expect(summary.contains("Image 3 is plugin.dylib \(uuid)"))
      #expect(!summary.contains("unused.dylib"))
      #expect(!summary.contains("private"))
      #expect(!summary.contains("net.example.reader"))
    }
  }

  @Test func crashLimits() async throws {
    try await withTemporaryFolder { root in
      let files = FileManager.default
      for index in 0...DiagnosticsBundle.crashCount {
        let url = root.appending(path: "Emulatte-\(index).crash")
        var report = Data("Exception Type: error \(index)".utf8)
        if index == 1 { report.append(Data(repeating: 32, count: DiagnosticsBundle.crashBytes)) }
        try report.write(to: url)
        try files.setAttributes(
          [.modificationDate: Date(timeIntervalSince1970: TimeInterval(index + 1))],
          ofItemAtPath: url.path)
      }
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.reports = root
      bundle.includeCrashes = true
      let folder = root.appending(path: "diagnostics")
      try await bundle.collect(in: folder)
      let names = try files.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".txt") }
      #expect(names.count == DiagnosticsBundle.crashCount - 1)
      let reports = try names.map { try contents(folder, $0) }.joined()
      #expect(!reports.contains("error 0"))
      #expect(!reports.contains("error 1"))
      #expect(try contents(folder, "manifest.json").contains("over the crash size limit"))
    }
  }

  /// Lets the deadlines pass together, once this many have started. Requests that
  /// took turns would wait here for good.
  private actor Deadlines {
    private(set) var started: [Duration] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private let count: Int

    init(_ count: Int) { self.count = count }

    func wait(_ duration: Duration) async {
      started.append(duration)
      if started.count < count {
        await withCheckedContinuation { held.append($0) }
      } else {
        for one in held { one.resume() }
        held = []
      }
    }
  }

  /// A socket that queues connections and never answers. A connection waits in
  /// the queue, so this shows whether one was made. It cannot show what was asked.
  private struct Listener: Sendable {
    let descriptor: Int32

    init(at url: URL) throws {
      descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
      try #require(descriptor >= 0)
      var address = sockaddr_un()
      let path = Array(url.path.utf8)
      try #require(path.count < MemoryLayout.size(ofValue: address.sun_path))
      address.sun_family = sa_family_t(AF_UNIX)
      address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
      let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      try #require(bound == 0)
      try #require(listen(descriptor, 8) == 0)
    }

    /// Never blocks.
    var hasConnection: Bool {
      var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
      return poll(&entry, 1, 0) == 1
    }
  }

  @Test func aFilesOnlyReportConnectsToNothing() async throws {
    try await withTemporaryFolder { root in
      let control = try Listener(at: root.appending(path: "control.sock"))
      defer { close(control.descriptor) }
      let guest = try Listener(at: root.appending(path: "vsock.sock"))
      defer { close(guest.descriptor) }
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.runtime = root
      bundle.includeApps = true
      bundle.filesOnly = true
      let folder = root.appending(path: "diagnostics")
      try await bundle.collect(in: folder)
      _ = await bundle.collectingAndroidLog()
      #expect(!control.hasConnection)
      #expect(!guest.hasConnection)
      let manifest = try contents(folder, "manifest.json")
      #expect(manifest.contains("did not ask the engine or Android"))
      #expect(!manifest.contains("unavailable or timed out"))
    }
  }

  /// The running app may have refused, and then the command must not go around it.
  @Test func aReportThatWasRefusedConnectsToNothing() async throws {
    try await withTemporaryFolder { root in
      let control = try Listener(at: root.appending(path: "control.sock"))
      defer { close(control.descriptor) }
      let guest = try Listener(at: root.appending(path: "vsock.sock"))
      defer { close(guest.descriptor) }
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.runtime = root
      bundle.includeApps = true
      bundle.reportProblem = .noAnswer
      let folder = root.appending(path: "diagnostics")
      try await bundle.collect(in: folder)
      _ = await bundle.collectingAndroidLog()
      #expect(!control.hasConnection)
      #expect(!guest.hasConnection)
      #expect(try contents(folder, "manifest.json").contains("from the running app"))
    }
  }

  @Test func aFullReportConnectsToTheEngine() async throws {
    try await withTemporaryFolder { root in
      let control = try Listener(at: root.appending(path: "control.sock"))
      defer { close(control.descriptor) }
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.runtime = root
      // Each deadline passes once a connection is there, however long that takes.
      // The suite's time limit ends a report that never connects.
      bundle.wait = { _ in
        while !control.hasConnection {
          try Task.checkCancellation()
          await Task.yield()
        }
      }
      try await bundle.collect(in: root.appending(path: "diagnostics"))
      #expect(control.hasConnection)
    }
  }

  @Test func silentControlSocket() async throws {
    try await withTemporaryFolder { root in
      let server = socket(AF_UNIX, SOCK_STREAM, 0)
      try #require(server >= 0)
      defer { close(server) }
      var address = sockaddr_un()
      let path = Array(root.appending(path: "control.sock").path.utf8)
      try #require(path.count < MemoryLayout.size(ofValue: address.sun_path))
      address.sun_family = sa_family_t(AF_UNIX)
      address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
      let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      try #require(result == 0)
      try #require(listen(server, 8) == 0)
      // The connections queue successfully, but nobody accepts them or answers.
      var bundle = DiagnosticsBundle(settings: RuntimeConfiguration())
      bundle.runtime = root
      let folder = root.appending(path: "diagnostics")
      let deadlines = Deadlines(2)
      bundle.wait = { await deadlines.wait($0) }
      // Only a deadline can end this, since the socket never answers.
      try await bundle.collect(in: folder)
      let timeout = DiagnosticsBundle.requestTimeout
      #expect(await deadlines.started == [timeout, timeout])
      let manifest = try contents(folder, "manifest.json")
      #expect(manifest.contains("Control socket"))
      #expect(manifest.contains("Engine counters unavailable"))
    }
  }
}
