import Foundation
import Testing

@testable import PlayerCore

@Suite("New device identifiers")
struct IdentityNoticeTests {
  private func withInstance(_ body: (UUID, InstanceStore) throws -> Void) throws {
    let store = InstanceStore(
      support: FileManager.default.temporaryDirectory.appending(path: "identity-\(UUID().uuidString)"))
    defer { try? FileManager.default.removeItem(at: store.support) }
    try body(try store.create(release: nil).id, store)
  }

  private func record(_ id: UUID, _ store: InstanceStore) throws -> InstanceRecord {
    try #require(try InstanceRecord.read(in: store.directory(id)))
  }

  @Test func onlyAnEngineWithTheWordIsHeard() {
    #expect(RuntimeGates(engine: ["instance-identity"], image: []).instanceIdentity)
    #expect(!RuntimeGates(engine: ["instance-state", "milestones"], image: []).instanceIdentity)
  }

  @Test func waitsInTheRecordUntilDismissedAndNeverComesBack() throws {
    try withInstance { id, store in
      var notice = IdentityNotice()
      notice.engineStarted()
      try notice.replaced(in: id, store: store)
      let first = try #require(notice.pending)

      // The app quit before anybody saw it, and Android starts again without the event.
      var reopened = IdentityNotice()
      reopened.engineStarted()
      reopened.read(try record(id, store))
      #expect(reopened.pending == first)
      let stale = try record(id, store)
      try reopened.dismiss(store: store)
      #expect(reopened.pending == nil)
      // A read that began before the dismissal ends after it.
      reopened.read(stale)
      #expect(reopened.pending == nil)

      var next = IdentityNotice()
      next.engineStarted()
      next.read(try record(id, store))
      #expect(next.pending == nil)
    }
  }

  @Test func aRepeatedEventInOneRunTellsNothingNew() throws {
    try withInstance { id, store in
      var notice = IdentityNotice()
      notice.engineStarted()
      try notice.replaced(in: id, store: store)
      try notice.dismiss(store: store)
      // The connection dropped and the engine repeats itself.
      try notice.replaced(in: id, store: store)
      #expect(notice.pending == nil)
      #expect(try record(id, store).settings[IdentityNotice.key] == nil)
      // Damaged once more, in a later run.
      notice.engineStarted()
      try notice.replaced(in: id, store: store)
      #expect(notice.pending != nil)
    }
  }

  @Test func belongsToOneInstance() throws {
    try withInstance { id, store in
      let other = try store.create(release: nil).id
      var notice = IdentityNotice()
      notice.engineStarted()
      try notice.replaced(in: id, store: store)
      let first = notice.pending
      // A read that began before the event keeps it.
      var before = try record(id, store)
      before.settings = [:]
      notice.read(before)
      #expect(notice.pending == first)
      notice.read(try record(other, store))
      #expect(notice.pending == nil)
      notice.follow(id)
      notice.read(try record(id, store))
      #expect(notice.pending == first)
    }
  }

  @Test func showsEvenIfTheRecordCannotBeWritten() throws {
    try withInstance { id, store in
      try FileManager.default.removeItem(at: store.directory(id))
      var notice = IdentityNotice()
      notice.engineStarted()
      #expect(throws: (any Error).self) { try notice.replaced(in: id, store: store) }
      #expect(notice.pending != nil)
    }
  }
}
