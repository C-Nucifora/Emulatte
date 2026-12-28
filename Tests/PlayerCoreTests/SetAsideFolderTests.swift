import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@Suite("Folders set aside earlier")
struct SetAsideFolderTests {
  private let files = FileManager.default
  private let stamp = "2026-12-24 12.34.56"

  private func withStore(_ test: (InstanceStore, InstanceRecord) throws -> Void) throws {
    let support = files.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: support) }
    let store = InstanceStore(support: support)
    try test(store, store.create(release: nil))
  }

  private func copy(
    _ record: InstanceRecord, in store: InstanceStore, stamp: String
  ) throws -> URL {
    let folder = store.root.appending(path: "\(record.id) set aside \(stamp)", directoryHint: .isDirectory)
    try PlayerPaths.privateDirectory(folder)
    try record.write(in: folder)
    return folder
  }

  @Test func currentInstanceQuestionExplainsPreferencesSharedWithADatedCopy() throws {
    try withStore { store, record in
      let current = try #require(store.entries().first)
      func question() throws -> String {
        InstanceText.removal(
          state: .init(kind: .none), usage: nil, entry: current, sharesPreferences: try store.sharesPreferences(current))
      }
      #expect(try question().contains("won’t restore settings, sharing permissions or app launchers"))
      _ = try copy(record, in: store, stamp: stamp)
      let shared = try question()
      #expect(shared.contains("The folder and its data stay in the Trash until you empty it."))
      #expect(shared.contains("Emulatte keeps Mac preferences shared with another copy."))
      #expect(!shared.contains("sharing permissions or app launchers"))
    }
  }

  @Test func recogniseOnlyCompleteNamesAndKeepFinderCopiesReadOnly() throws {
    try withStore { store, record in
      let valid = try copy(record, in: store, stamp: stamp)
      let copies = [" 2", " copy", " copy 3", " (2)", " Kopie", " copie", " notes", " set aside again", "\u{301}"]
      for suffix in copies {
        _ = try copy(record, in: store, stamp: stamp + suffix)
      }
      let other = ["2026-02-29 12.34.56", "2026-01-01 25.00.00", "2026-2-01 12.34.56", "", "Kopie"]
      for name in other {
        _ = try copy(record, in: store, stamp: name)
      }
      for name in ["\(record.id) set Aside another", "ABC set aside \(stamp)"] {
        try PlayerPaths.privateDirectory(store.root.appending(path: name))
      }
      let entries = store.entries()
      #expect(entries.count == copies.count + other.count + 2)
      #expect(entries.compactMap(\.instance) == [record.id])
      let folders = entries.filter { $0.setAside != nil }
      #expect(folders.filter(\.canRemove).map(\.folder) == [valid])
      #expect(Set(folders.map { $0.managementName(in: entries) }).count == folders.count)
      for entry in folders {
        #expect(entry.record == record)
        if entry.canRemove {
          #expect(entry.managementName(in: entries).contains("Set aside 2026-12-24 12:34:56"))
        } else {
          #expect(entry.managementName(in: entries).contains(entry.folder.lastPathComponent.trimmingCharacters(in: .whitespaces)))
        }
        #expect(throws: PlayerError.self) { try InstanceRecord.read(in: entry.folder) }
        #expect(throws: PlayerError.self) { try store.rename(entry, to: "New name") }
        #if os(macOS)
          #expect(throws: PlayerError.self) { try RuntimeConfiguration().selecting(entry, source: nil) }
        #endif
        if !entry.canRemove {
          #expect(throws: PlayerError.self) { try store.checkRemoval(entry, state: .init(kind: .confirmed)) }
          #expect(throws: PlayerError.self) {
            try InstanceRecord.moveWithoutSettings(in: entry) { _ in
              Issue.record("Moved a Finder copy")
              return nil
            }
          }
        }
      }
    }
  }

  @Test func removingOneOfThreeCopiesKeepsTheLiveInstanceAndPreferences() throws {
    try withStore { store, original in
      let live = store.directory(original.id)
      var camera = CameraSettings()
      camera.enabled = true
      try camera.save(original.id, store: store)
      var features = InstanceFeatures()
      features.allowLocalNetwork = true
      try features.save(original.id, store: store)
      let record = try store.record(of: original.id).record
      let a = try copy(record, in: store, stamp: stamp)
      let b = try copy(record, in: store, stamp: "2026-12-24 12.34.57")
      let entries = store.entries()
      let entry = try #require(entries.first { $0.folder == a })
      let second = try #require(entries.first { $0.folder == b })
      #expect(entry.managementName(in: entries) != second.managementName(in: entries))
      let pending = try InstanceState(line: InstanceStateTests.pending(attempts: 0))
      let liveEntry = try #require(entries.first { $0.instance == original.id })
      #expect(throws: PlayerError.self) { try store.checkRemoval(liveEntry, state: pending) }
      try store.checkRemoval(entry, state: pending)
      let question = InstanceText.removal(state: pending, usage: nil, entry: entry)
      #expect(question.contains("Both Android versions") && question.contains("waiting update"))
      #expect(question.contains("The folder takes up space until you empty the Trash."))
      let restoredPair = try InstanceState(line: "state=damaged reason=replaced-disks current=3 previous=1")
      let restoredQuestion = InstanceText.removal(state: restoredPair, usage: nil, entry: entry)
      #expect(restoredQuestion.contains("Both Android versions") && restoredQuestion.contains("waiting update"))
      let ordinary = InstanceText.removal(state: .init(kind: .confirmed), usage: nil, entry: entry)
      #expect(!ordinary.contains("Both Android versions"))
      #expect(ordinary.contains("The folder takes up space until you empty the Trash."))
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let key = InstancePreferences.clipboard
      defaults.set([original.id.uuidString], forKey: key)
      let trash = store.support.appending(path: "Trash")
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { pending }, confirmed: .init(kind: .confirmed), defaults: defaults) { _ in
          Issue.record("An update appeared after the question")
          return nil
        }
      }
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { .init(kind: .confirmed) }, confirmed: pending, defaults: defaults) { _ in
          Issue.record("The update finished after the question")
          return nil
        }
      }
      try store.remove(entry, state: {
        #expect(throws: PlayerError.self) { try SessionLock(support: store.support, shared: true) }
        #expect(throws: PlayerError.self) { try InstanceLock(folder: a) }
        return pending
      }, confirmed: pending, defaults: defaults) { target in
        #expect(target == a)
        try files.moveItem(at: target, to: trash)
        return trash
      }
      #expect(defaults.stringArray(forKey: key) == [original.id.uuidString])
      #expect(try store.record(of: original.id).record == record)
      #expect(store.entries().first { $0.folder == b }?.record == record)
      try files.moveItem(at: trash, to: a)
      let restored = try #require(store.entries().first { $0.folder == a })
      #expect(restored.instance == nil && restored.record?.settings.isEmpty == true)
      try files.moveItem(at: live, to: store.support.appending(path: "live"))
      try files.moveItem(at: a, to: live)
      #expect(!CameraSettings.load(original.id, store: store).enabled)
      #expect(!InstanceFeatures.load(original.id, store: store).allowLocalNetwork)
    }
  }

  @Test func aLiveFolderAloneKeepsItsPreferencesWhenAnotherRecordCannotBeRead() throws {
    try withStore { store, record in
      let folder = try copy(record, in: store, stamp: stamp)
      let foreign = InstanceRecord(name: "Another")
      try foreign.write(in: folder)
      let entry = try #require(store.entries().first { $0.folder == folder })
      #expect(entry.record == nil && entry.needsRecordSetAside)
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let key = InstancePreferences.notifications
      defaults.set([record.id.uuidString], forKey: key)
      let trash = store.support.appending(path: "Trash")
      try store.remove(entry, state: { .init(kind: .none) }, defaults: defaults) { target in
        try files.moveItem(at: target, to: trash)
        return trash
      }
      #expect(defaults.stringArray(forKey: key) == [record.id.uuidString])
      #expect(!files.fileExists(atPath: trash.appending(path: InstanceRecord.fileName).path))
      #expect(files.fileExists(atPath: trash.appending(path: InstanceRecord.setAsideName).path))
      #expect(try store.record(of: record.id).record == record)
    }
  }

  @Test func onlyTheLastFolderClearsPreferences() throws {
    try withStore { store, record in
      _ = try store.setAside(store.directory(record.id), now: Date(timeIntervalSince1970: 1_800_000_000))
      _ = try copy(record, in: store, stamp: stamp)
      let suite = UUID().uuidString
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let permission = "accessibilitySharing.\(record.id).\(UUID())"
      defaults.set("denied", forKey: permission)
      let entries = store.entries()
      try #require(entries.count == 2)
      for (index, entry) in entries.enumerated() {
        try store.remove(entry, state: { .init(kind: .confirmed) }, defaults: defaults) { folder in
          let trash = store.support.appending(path: "Trash \(index)")
          try files.moveItem(at: folder, to: trash)
          return trash
        }
        #expect(defaults.string(forKey: permission) == (index == 0 ? "denied" : nil))
      }
    }
  }

  @Test func datedFolderMustStillBeTheSameAndUnlocked() throws {
    try withStore { store, record in
      let folder = try copy(record, in: store, stamp: stamp)
      let entry = try #require(store.entries().first { $0.folder == folder })
      let idle = InstanceState(kind: .confirmed)
      try store.checkRemoval(entry, state: idle)
      func attempt() throws {
        try store.remove(entry, state: { idle }) { _ in
          Issue.record("Moved a busy or replaced folder")
          return nil
        }
      }
      do {
        let manager = try SessionLock(support: store.support)
        defer { withExtendedLifetime(manager) {} }
        #expect(throws: PlayerError.self) { try attempt() }
      }
      let lock = try InstanceLock(folder: folder)
      #expect(throws: PlayerError.self) { try attempt() }
      lock.unlock()
      try files.moveItem(at: folder, to: store.support.appending(path: "original"))
      _ = try copy(record, in: store, stamp: stamp)
      #expect(throws: PlayerError.self) { try attempt() }
      #expect(store.entries().first { $0.folder == folder }?.record == record)
      try files.removeItem(at: folder)
      try files.createSymbolicLink(at: folder, withDestinationURL: store.directory(record.id))
      #expect(throws: PlayerError.self) { try attempt() }
      #expect(store.entries().count == 1)
    }
  }
}
