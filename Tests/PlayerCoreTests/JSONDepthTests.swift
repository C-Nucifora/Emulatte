import Foundation
import Testing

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
    let defaults = try #require(UserDefaults(suiteName: id.uuidString))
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

  /// The clean-up of launchers reads the ledger where it must not touch the disk.
  @Test func aLedgerCanBeReadWithoutKeepingACopy() throws {
    typealias Ledger = SavedRecord<[String: [String]]>
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(Ledger.readableLedger("launcherApps", defaults: defaults) == nil)
    defaults.set(Data("[".utf8), forKey: "launcherApps")
    #expect(Ledger.readableLedger("launcherApps", defaults: defaults) == nil)
    #expect(defaults.data(forKey: "launcherApps") == Data("[".utf8))
    let saved = ["/one": ["a/A"]]
    defaults.set(try Ledger.ledgerData(saved), forKey: "launcherApps")
    #expect(Ledger.readableLedger("launcherApps", defaults: defaults) == saved)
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
      try await reject { _ = try await GuestFiles(socketPath: $0.socketPath).diagnosticLog() }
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
