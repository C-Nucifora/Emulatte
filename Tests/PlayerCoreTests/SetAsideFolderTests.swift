import Foundation
import Testing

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

  @Test func recogniseOnlyCompleteNamesAndKeepFinderCopiesReadOnly() throws {
    try withStore { store, record in
      let valid = try copy(record, in: store, stamp: stamp)
      for suffix in [" 2", " copy", " copy 3"] {
        _ = try copy(record, in: store, stamp: stamp + suffix)
      }
      for name in ["\(record.id) set aside 2026-02-29 12.34.56", "\(record.id) set aside 2026-01-01 25.00.00",
                   "\(record.id) set aside 2026-2-01 12.34.56", "\(record.id) set aside \(stamp) notes",
                   "\(record.id) set Aside \(stamp)", "ABC set aside \(stamp)", "\(record.id) set aside "] {
        try PlayerPaths.privateDirectory(store.root.appending(path: name))
      }
      let entries = store.entries()
      #expect(entries.count == 5)
      #expect(entries.compactMap(\.instance) == [record.id])
      let folders = entries.filter { $0.setAside != nil }
      #expect(folders.filter(\.canRemove).map(\.folder) == [valid])
      #expect(Set(folders.map { $0.managementName(in: entries) }).count == 4)
      for entry in folders {
        #expect(entry.record == record)
        #expect(entry.managementName(in: entries).contains("Set aside 2026-12-24 12:34:56"))
        #expect(throws: PlayerError.self) { try InstanceRecord.read(in: entry.folder) }
        #expect(throws: PlayerError.self) { try store.rename(entry, to: "New name") }
        #if os(macOS)
          #expect(throws: PlayerError.self) { try RuntimeConfiguration().selecting(entry, source: nil) }
        #endif
        if !entry.canRemove {
          #expect(throws: PlayerError.self) { try store.checkRemoval(entry, state: .init(kind: .confirmed)) }
        }
      }
    }
  }
}
