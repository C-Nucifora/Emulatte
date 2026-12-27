import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@Suite(.serialized, .offSwiftThreads)
struct SharingRecordTests {
  @Test func recoveryNeverEnablesOtherInstances() throws {
    let name = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appending(path: name)
    let defaults = try #require(testDefaults(suiteName: name))
    defer {
      defaults.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: root)
    }
    let id = UUID(), other = UUID()
    let host = HostStateStore(defaults: defaults, support: root)
    let location = LocationChoiceStore(defaults: defaults, support: root)
    let damaged = Data("{".utf8)
    defaults.set(damaged, forKey: HostStateStore.key)
    defaults.set(damaged, forKey: LocationChoiceStore.key)
    let all = Set(GuestHostState.Item.allCases)
    #expect(host[id].off == all)
    #expect(location[id.uuidString].mode == .off)
    var choice = host[id]
    choice.set(.appearance, on: true)
    host[id] = choice
    location[id.uuidString] = LocationChoice(mode: .fixed)
    #expect(host[id].isOn(.appearance))
    #expect(host[other].off == all)
    #expect(location[other.uuidString].mode == .off)
    let recovered = root.appending(path: "Recovered Settings")
    let files = try FileManager.default.contentsOfDirectory(at: recovered, includingPropertiesForKeys: nil)
    #expect(files.count == 2)
    for file in files { #expect(try Data(contentsOf: file) == damaged) }
  }

  @Test func malformedSharingChoicesNeverGrantAccess() throws {
    let name = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appending(path: name)
    let defaults = try #require(testDefaults(suiteName: name))
    defer {
      defaults.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: root)
    }
    for key in [InstancePreferences.clipboard, InstancePreferences.notifications] {
      defaults.set([name, "broken"], forKey: key)
      let record = InstancePreferences.sharing(key, defaults: defaults, support: root)
      #expect(record.value == nil)
      #expect(record.canReplace)
      #expect(defaults.stringArray(forKey: key) == [name, "broken"])
    }
    let directory = root.appending(path: "Recovered Settings")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
  }

  @Test func cleanupLeavesUndecodableRecordsAlone() throws {
    let id = UUID()
    let root = FileManager.default.temporaryDirectory.appending(path: id.uuidString)
    let defaults = try #require(testDefaults(suiteName: id.uuidString))
    defer {
      defaults.removePersistentDomain(forName: id.uuidString)
      try? FileManager.default.removeItem(at: root)
    }
    let data = try JSONEncoder().encode([id.uuidString: ["damaged": true]])
    let keys = [LocationChoiceStore.key, HostStateStore.key]
    for key in keys { defaults.set(data, forKey: key) }
    try InstancePreferences.forget(id, defaults: defaults, support: root)
    for key in keys { #expect(defaults.data(forKey: key) == data) }
  }

  @Test func preferenceByteBoundary() throws {
    let name = UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appending(path: name)
    let defaults = try #require(testDefaults(suiteName: name))
    defer {
      defaults.removePersistentDomain(forName: name)
      try? FileManager.default.removeItem(at: root)
    }
    var record = Data("{}".utf8)
    record.append(Data(repeating: 32, count: (4 << 20) - record.count))
    for key in [HostStateStore.key, LocationChoiceStore.key] {
      defaults.set(record, forKey: key)
      let current = SavedRecord<[String: String]>.json(
        key, defaults: defaults, message: "", bytes: 4 << 20, support: root)
      #expect(current.value != nil)
      defaults.set(record + Data([32]), forKey: key)
    }
    let id = UUID()
    #expect(HostStateStore(defaults: defaults, support: root)[id].off == Set(GuestHostState.Item.allCases))
    #expect(LocationChoiceStore(defaults: defaults, support: root)[id.uuidString].mode == .off)
    let folder = root.appending(path: "Recovered Settings")
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
  }

  @Test(arguments: [32_768, 65_536])
  func dictionaryLimits(_ values: Int) throws {
    let keys = (0..<4_096).map { "\"\($0)\":0" }.joined(separator: ",")
    try JSONScan.read(Data(("{"+keys+"}").utf8), maxValues: values, maxKeys: 4_096)
    #expect(throws: JSONScan.Failure.tooLarge) {
      try JSONScan.read(Data(("{"+keys+",\"extra\":0}").utf8), maxValues: values, maxKeys: 4_096)
    }
    let array = String(repeating: "0,", count: values - 2)
    try JSONScan.read(Data(("[" + array + "0]").utf8), maxValues: values)
    #expect(throws: JSONScan.Failure.tooLarge) {
      try JSONScan.read(Data(("[" + array + "0,0]").utf8), maxValues: values)
    }
  }
}
