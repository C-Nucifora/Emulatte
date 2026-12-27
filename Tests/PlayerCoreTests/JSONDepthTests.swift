import Foundation
import Synchronization
import Testing
import TestSupport

@testable import PlayerCore

struct JSONDepthTests {
  @Test(arguments: ["[", #"{"a":"#])
  func outsideBytes(_ opening: String) throws {
    let body = Data(String(repeating: opening, count: 513).utf8)
    #expect(throws: JSONScan.Failure.tooLarge) { try CheckedJSON(body, bytes: 16 << 20) }
    for operation in ["list", "app.info", "displays", "obb.list", "image.info", "install"] {
      #expect(throws: JSONScan.Failure.tooLarge) { try GuestReplyScan.check(body, operation: operation) }
    }
    #expect(throws: VirtualDeviceError.invalidReply) { try VirtualDeviceReply.decode(body) }
    #expect(InstanceRecord.decode(body) == nil)
    let id = UUID()
    let defaults = try #require(testDefaults(suiteName: id.uuidString))
    let root = FileManager.default.temporaryDirectory.appending(path: id.uuidString)
    defer {
      defaults.removePersistentDomain(forName: id.uuidString)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try body.write(to: root.appending(path: InstanceRecord.fileName))
    #expect(throws: PlayerError.self) { try InstanceRecord.read(in: root) }
    for key in [HostStateStore.key, LocationChoiceStore.key, "launcherApps", "runtimeConfiguration",
                OutputPreferences.key(id)] {
      defaults.set(body, forKey: key)
    }
    let location = LocationChoiceStore(defaults: defaults, support: root)
    let host = HostStateStore(defaults: defaults, support: root)
    #expect(location[id.uuidString].mode == .off)
    #expect(host[id].off == Set(GuestHostState.Item.allCases))
    #expect(OutputPreferences(defaults: defaults).load(id).muted == false)
    let ledger = SavedRecord<[String: [String]]>.launcherLedger("launcherApps", defaults: defaults, support: root)
    let runtime = SavedRecord<Int>.json(
      "runtimeConfiguration", defaults: defaults, message: "", bytes: 64 << 10, support: root)
    #expect(ledger.value == nil)
    #expect(runtime.value == nil)
  }

  /// The clean-up of launchers also runs while the app quits, where a disk that
  /// stalls must not hold it up.
  @Test func theCleanUpNeverCopiesADamagedLedger() throws {
    typealias Ledger = SavedRecord<[String: [String]]>
    let key = "launcherApps"
    let name = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: name))
    let root = FileManager.default.temporaryDirectory.appending(path: name)
    defer {
      defaults.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: root)
    }
    let copies = Mutex(0)
    try RecoveredSettings.$onPreserve.withValue({ _ in copies.withLock { $0 += 1 } }) {
      let damaged = Data("[".utf8)
      defaults.set(damaged, forKey: key)
      #expect(Ledger.readableLedger(key, defaults: defaults) == nil)
      try Ledger.updateReadableLedger(key, defaults: defaults) { _ in
        Issue.record("Changed a damaged ledger")
      }
      // It is damaged between the look and the save.
      defaults.set(try Ledger.ledgerData(["/one": ["a/A"]]), forKey: key)
      try Ledger.updateReadableLedger(key, defaults: defaults) { ledger in
        ledger = [:]
        defaults.set(damaged, forKey: key)
      }
      #expect(defaults.data(forKey: key) == damaged && copies.withLock { $0 } == 0)
      // The ordinary reader does make a copy, so the count works.
      #expect(Ledger.launcherLedger(key, defaults: defaults, support: root).value == nil)
      #expect(copies.withLock { $0 } == 1)
    }
  }

  @Test func theCleanUpOnlyWritesWhatItChanged() throws {
    typealias Ledger = SavedRecord<[String: [String]]>
    let key = "launcherApps"
    let name = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    // Any write would lose the spaces.
    let saved = Data(#"{ "/one" : [ "a/A" ] }"#.utf8)
    defaults.set(saved, forKey: key)
    try Ledger.updateReadableLedger(key, defaults: defaults) { _ in }
    #expect(defaults.data(forKey: key) == saved)
    // A newer ledger wins over a result from an older one.
    let newer = try Ledger.ledgerData(["/two": ["b/B"]])
    try Ledger.updateReadableLedger(key, defaults: defaults) { ledger in
      ledger = [:]
      defaults.set(newer, forKey: key)
    }
    #expect(defaults.data(forKey: key) == newer)
    try Ledger.updateReadableLedger(key, defaults: defaults) { $0 = [:] }
    #expect(Ledger.readableLedger(key, defaults: defaults) == [:])
  }

  #if os(macOS)
    @Test(arguments: ["[", #"{"a":"#])
    func guestConnections(_ opening: String) async throws {
      let body = String(repeating: opening, count: 513)
      #expect(throws: GuestError.self) { try TextInputEvent.read(Data(body.utf8)) }
      func reject(_ error: GuestError = .invalidReply, _ operation: (GuestClient) async throws -> Void)
        async throws
      {
        try await withGuest(
          script: { guest in
            _ = try guest.request()
            try guest.reply(body)
          },
          test: { client in await expectError(error) { try await operation(client) } })
      }
      try await reject { _ = try await $0.accessibilityStatus() }
      try await reject { try await GuestClipboardSession(guest: $0).watch { _ in } }
      try await reject { _ = try await $0.setClock(millis: 1) }
      try await reject { _ = try await GuestFiles(route: $0.route).diagnosticLog() }
      try await withTemporaryFolder { folder in
        let root = try selectedFolder(folder)
        try await reject { try await $0.shareFolder(root) {} }
      }
      try await reject { _ = try await $0.notificationAccess(request: false) }
      try await reject { _ = try await $0.setHostState(GuestHostState()) }
      try await reject { _ = try await $0.setLocationEnabled(false) }
      try await reject(.replyTooLarge) { _ = try await $0.displayStates() }
      try await reject(.replyTooLarge) { _ = try await $0.appInfo(package: "com.example") }
      try await reject(.replyTooLarge) { _ = try await $0.list() }
    }
  #endif
}
