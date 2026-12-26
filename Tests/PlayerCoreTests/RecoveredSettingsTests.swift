import Foundation
import Testing

@testable import PlayerCore

struct RecoveredSettingsTests {
  @Test func recoveryIsPrivateAndKeepsOnlyFourDistinctCopies() throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: support) }
    func save(_ byte: UInt8, key: String = "runtimeConfiguration") throws -> URL {
      try #require(RecoveredSettings.preserve(Data([byte]), record: key, message: "", support: support))
    }
    func mode(_ url: URL) throws -> Int? {
      try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }
    let first = try save(1)
    let folder = support.appending(path: "Recovered Settings")
    #expect(first.deletingLastPathComponent().path == folder.path)
    #expect(try mode(folder) == 0o700)
    #expect(try mode(first) == 0o600)
    #expect(try save(1) == first)
    try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: first.path)
    let other = try save(1, key: "locationChoices")
    for i in UInt8(2)...5 { _ = try save(i) }
    #expect(!files.fileExists(atPath: first.path))
    #expect(try Data(contentsOf: other) == Data([1]))
    #expect(try files.contentsOfDirectory(atPath: folder.path).count == 5)
  }

  @Test func runtimeBackupPrecedesReplacement() throws {
    let id = UUID().uuidString
    let support = FileManager.default.temporaryDirectory.appending(path: id)
    let defaults = try #require(UserDefaults(suiteName: id))
    defer {
      defaults.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: support)
    }
    var bytes = Data("123".utf8)
    bytes.append(Data(repeating: 32, count: (64 << 10) - bytes.count))
    func read() -> SavedRecord<Int> {
      .json("runtimeConfiguration", defaults: defaults, message: "", bytes: 64 << 10, support: support)
    }
    defaults.set(bytes, forKey: "runtimeConfiguration")
    guard case .valid(123) = read() else { Issue.record("Refused an in-budget record"); return }
    bytes.append(32)
    defaults.set(bytes, forKey: "runtimeConfiguration")
    guard case .damaged(true) = read() else { Issue.record("Missing backup"); return }
    let folder = support.appending(path: "Recovered Settings")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    #expect(files.count == 1)
    let backup = try #require(files.first)
    #expect(try Data(contentsOf: backup) == bytes)
  }

  @Test func ledgerByteBoundary() throws {
    let value = String(repeating: "x", count: (32 << 20) - 2)
    let data = try SavedRecord<String>.ledgerData(value)
    #expect(data.count == 32 << 20)
    #expect(throws: JSONScan.Failure.tooLarge) { try SavedRecord<String>.ledgerData(value + "x") }
  }

  @Test(arguments: [4_096, 8_192, 131_074])
  func smallRecordsLegacyControlsAndLedgerValues(_ count: Int) throws {
    let prefix = "[" + String(repeating: "0,", count: count - 2)
    try JSONScan.read(Data((prefix + "0]").utf8), maxValues: count)
    #expect(throws: JSONScan.Failure.tooLarge) {
      try JSONScan.read(Data((prefix + "0,0]").utf8), maxValues: count)
    }
  }

  @Test func countLedgerAssociationsAcrossOwners() throws {
    let entries = Array(repeating: "a", count: 32_768)
    let ledger = ["one": entries, "two": entries]
    _ = try SavedRecord<[String: [String]]>.ledgerData(ledger)
    #expect(throws: JSONScan.Failure.tooLarge) {
      try SavedRecord<[String: [String]]>.ledgerData(ledger.merging(["three": ["a"]]) { $1 })
    }
  }

  @Test func failedPreservationForbidsReplacement() throws {
    let id = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: id))
    let root = FileManager.default.temporaryDirectory.appending(path: id)
    defer {
      defaults.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: root)
    }
    try Data().write(to: root)
    defaults.set("damaged", forKey: "runtimeConfiguration")
    let result = SavedRecord<Int>.json(
      "runtimeConfiguration", defaults: defaults, message: "", bytes: 64 << 10, support: root)
    #expect(!result.canReplace)
    #expect(defaults.string(forKey: "runtimeConfiguration") == "damaged")
  }
}

extension RecoveredSettingsTests {
  @Test func unsafeBackupsAndInterruptedPublicationDoNotBlockSaving() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: root) }
    func save() throws -> URL {
      try #require(RecoveredSettings.preserve(Data([1]), record: "sound", message: "", support: root))
    }
    let first = try save()
    let folder = first.deletingLastPathComponent()
    try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: first.path)
    let second = try save()
    #expect(first != second)
    try files.removeItem(at: second)
    try files.createSymbolicLink(at: second, withDestinationURL: first)
    let third = try save()
    #expect(second != third)
    try files.linkItem(at: third, to: root.appending(path: "other"))
    let fourth = try save()
    #expect(third != fourth)
    let temporary = folder.appending(path: "." + UUID().uuidString)
    try files.linkItem(at: fourth, to: temporary)
    #expect(try save() == fourth)
    #expect(!files.fileExists(atPath: temporary.path))
    #expect(try files.destinationOfSymbolicLink(atPath: second.path) == first.path)
  }

  @Test func recoveryBudgetsLeaveOriginalsAlone() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let files = FileManager.default
    defer { try? files.removeItem(at: root) }
    func preserve(_ data: Data, _ name: String) -> URL? {
      RecoveredSettings.preserve(data, record: name, message: "", support: root)
    }
    #expect(preserve(Data(count: RecoveredSettings.valueBytes + 1), "large") == nil)
    let first = try #require(preserve(Data(count: RecoveredSettings.valueBytes), "first"))
    let handle = try FileHandle(forWritingTo: first)
    try handle.truncate(atOffset: UInt64(RecoveredSettings.folderBytes - 1))
    try handle.close()
    #expect(preserve(Data([1]), "last") != nil)
    #expect(preserve(Data([1]), "over") == nil)
    try files.removeItem(at: first)
    for index in 1..<RecoveredSettings.fileCount {
      let url = first.deletingLastPathComponent().appending(path: "other-\(index)")
      try Data().write(to: url)
    }
    #expect(preserve(Data([2]), "extra") == nil)
    #expect(preserve(Data([1]), "last") != nil)
  }
}
