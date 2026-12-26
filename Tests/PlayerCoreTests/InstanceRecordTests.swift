import Foundation
import Testing

@testable import PlayerCore

@Suite("The app's record of an instance")
struct InstanceRecordTests {
  private func folder(_ id: UUID) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
      .appending(path: "records-\(UUID().uuidString)/\(id.uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  private func remove(_ folder: URL) {
    try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
  }

  @Test func fileNamesKeepTheirSuffixAndCannotReorderTheQuestion() {
    let stem = String(repeating: "a", count: 60)
    let shown = InstanceText.isolatedFileName("\(stem)\r\n\u{202e}data\u{2069}.obb")
    #expect(shown == "\u{2068}\(stem) data.obb\u{2069}")
  }

  @Test func sharingQuestionIdentifiesTheRunningInstance() throws {
    let guest = UUID()
    let record = InstanceRecord(name: "مرحبا\n\u{202E}Work")
    let folder = try folder(record.id)
    defer { remove(folder) }
    try record.write(in: folder)
    let question = InstanceText.accessibilityQuestion(folder: folder, guest: guest)
    #expect(question == "Share Android text and controls from \u{2068}مرحبا Work\u{2069} · \(record.id.uuidString.prefix(8)) with macOS?")
    let attached = InstanceText.accessibilityQuestion(folder: nil, guest: guest)
    #expect(attached == "Share Android text and controls from Running engine · \(guest.uuidString.prefix(8)) with macOS?")
  }

  @Test func readsBackWhatItWrote() throws {
    var record = InstanceRecord(name: "Android", release: TestRelease.make(3))
    record.waiting = TestRelease.make(4)
    record.wentBack = .init(identity: "images-9", version: "9", date: Date(timeIntervalSince1970: 1_800_000_000), automatic: true)
    try record.set(["external-camera", "keyboard"], for: "features")
    let folder = try folder(record.id)
    defer { remove(folder) }
    #expect(try InstanceRecord.read(in: folder) == nil)
    try record.write(in: folder)
    #expect(try InstanceRecord.read(in: folder) == record)
    let text = try String(contentsOf: folder.appending(path: "Instance.json"), encoding: .utf8)
    #expect(text.contains("\"format\" : 1") && text.contains("\"sequence\" : 3"))
    #expect(text.contains("\"fingerprint\" : \"emulatte/player/player_arm64:17/TEST/3:user/release-keys\""))
    let mode = try FileManager.default.attributesOfItem(atPath: folder.appending(path: "Instance.json").path)
    #expect(mode[.posixPermissions] as? Int == 0o600)
  }

  @Test func oversizedSettingsRemainInPlace() throws {
    let record = InstanceRecord(name: "Android")
    let folder = try folder(record.id)
    defer { remove(folder) }
    let file = folder.appending(path: InstanceRecord.fileName)
    try record.write(in: folder)
    var bytes = try Data(contentsOf: file)
    bytes.append(Data(repeating: 32, count: (4 << 20) - bytes.count))
    try bytes.write(to: file)
    #expect(try InstanceRecord.read(in: folder) == record)
    bytes.append(32)
    try bytes.write(to: file)
    let error = #expect(throws: PlayerError.self) { try InstanceRecord.update(in: folder) { $0.name = "New" } }
    #expect(error?.message.contains("larger than Emulatte reads") == true)
    #expect(!record.discardIfUnchanged(in: folder))
    #expect(try Data(contentsOf: file) == bytes)
    let items = String(repeating: "0,", count: 65_534)
    try InstanceRecord.checkSize(Data(("[" + items + "0]").utf8))
    #expect(throws: JSONScan.Failure.tooLarge) {
      try InstanceRecord.checkSize(Data(("[" + items + "0,0]").utf8))
    }
  }

  @Test func refusesRecordsItCannotVouchFor() throws {
    let record = InstanceRecord(name: "Android")
    let folder = try folder(record.id)
    defer { remove(folder) }
    let file = folder.appending(path: "Instance.json")
    try Data("{".utf8).write(to: file)
    #expect(throws: PlayerError.self) { try InstanceRecord.read(in: folder) }

    var newer = record
    newer.format = 2
    try newer.write(in: folder)
    let error = #expect(throws: PlayerError.self) { try InstanceRecord.read(in: folder) }
    #expect(error?.message.contains("newer version") == true)

    // A record copied in from another instance doesn't describe this one.
    try InstanceRecord(name: "Other").write(in: folder)
    #expect(throws: PlayerError.self) { try InstanceRecord.read(in: folder) }
  }

  @Test func settingsOfSeveralPartsShareTheFile() throws {
    struct Camera: Codable, Equatable {
      var enabled = true
      var facing = "front"
      var width = 1280
    }
    let record = InstanceRecord(name: "Android")
    let folder = try folder(record.id)
    defer { remove(folder) }
    try record.write(in: folder)
    try InstanceRecord.update(in: folder) { try $0.set(Camera(), for: "camera") }
    try InstanceRecord.update(in: folder) { try $0.set(["virtio-balloon"], for: "features") }
    let saved = try #require(try InstanceRecord.read(in: folder))
    #expect(saved.setting("camera", as: Camera.self) == Camera())
    #expect(saved.setting("features", as: [String].self) == ["virtio-balloon"])
    #expect(saved.setting("missing", as: Camera.self) == nil)
    #expect(saved.setting("camera", as: [String].self) == nil)
    // No record, nothing to change.
    let empty = try self.folder(UUID())
    defer { remove(empty) }
    #expect(try InstanceRecord.update(in: empty) { $0.name = "New" } == nil)
  }

  @Test func followsTheEnginesLabels() throws {
    let (first, second, third) = (TestRelease.make(1), TestRelease.make(2), TestRelease.make(3))
    func state(_ current: String, previous: String? = nil) -> InstanceState {
      InstanceState(
        kind: previous == nil ? .confirmed : .pending,
        current: .init(number: previous == nil ? 1 : 2, label: current, vbmeta: nil),
        previous: previous.map { .init(number: 1, label: $0, vbmeta: nil) },
        boot: .green(key: TestRelease.key))
    }
    var record = InstanceRecord(name: "Android", release: first)
    record.waiting = second
    record.follow(state(second.identity, previous: first.identity))
    #expect(record.release == first && record.waiting == second)
    record.follow(state(second.identity))
    #expect(record.release == second && record.waiting == nil)

    // A release the app has no note of is unknown, unless the image store vouches for it.
    record.follow(state(third.identity))
    #expect(record.release == nil)
    record.follow(state(third.identity), known: [third])
    #expect(record.release == third)

    // Both notes lost while an update waits.
    var lost = InstanceRecord(name: "Android")
    lost.follow(state(second.identity, previous: first.identity), known: [second])
    #expect(lost.release == nil && lost.waiting == second)

    // An instance that has not started keeps what its first start will install.
    var fresh = InstanceRecord(name: "Android", release: first)
    fresh.follow(InstanceState(kind: .none))
    #expect(fresh.release == first)
    // Images from a folder someone chose have no label and no release.
    fresh.follow(InstanceState(kind: .confirmed, current: .init(number: 1, label: nil, vbmeta: nil)))
    #expect(fresh.release == nil)
  }

  @Test func aRecoveredNoteMustMatchTheWaitingDisksAndTheirKey() {
    let first = TestRelease.make(1)
    let second = TestRelease.make(2)
    func state(
      label: String? = "images-2", previous: String = "images-1",
      boot: InstanceState.Boot? = .green(key: TestRelease.key)
    ) -> InstanceState {
      InstanceState(
        kind: .pending, current: .init(number: 2, label: label, vbmeta: nil),
        previous: .init(number: 1, label: previous, vbmeta: nil),
        android: .init(version: "17", patch: second.android.securityPatch), boot: boot)
    }
    let sameBuild = InstanceRecord.Release(
      version: second.version, sequence: second.sequence, identity: second.identity,
      android: first.android)
    for (engine, note) in [
      (state(label: nil), second), (state(label: "another"), second),
      (state(previous: second.identity), second), (state(boot: nil), second),
      (state(boot: .orange), second), (state(boot: .green(key: "another")), second),
      (state(), TestRelease.make(2, patch: "2026-11-05")), (state(), sameBuild),
    ] {
      var record = InstanceRecord(name: "Android", release: first)
      record.follow(engine, known: [note])
      #expect(record.waiting == nil)
    }
    var record = InstanceRecord(name: "Android", release: first)
    record.follow(state(), known: [second])
    #expect(record.release == first && record.waiting == second)
  }

  @Test func saysWhyAnInstanceCannotStart() {
    for kind in [InstanceState.Kind.none, .confirmed, .pending] {
      #expect(InstanceText.cannotStart(kind) == nil)
    }
    let reasons = ["no-manifest", "unknown-disks", "manifest", "disks", "later"]
    var texts = Set(reasons.compactMap { InstanceText.cannotStart(.damaged(reason: $0)) })
    for text in texts {
      #expect(text.contains("Restore the instance's whole folder from a backup"))
      #expect(!text.lowercased().contains("remove"))
    }
    for kind in [InstanceState.Kind.oldLayout, .newLayout, .other("frozen")] {
      texts.insert(InstanceText.cannotStart(kind) ?? "")
    }
    #expect(texts.count == 8)
    #expect(InstanceText.offersRemoval(.oldLayout))
    #expect(!InstanceText.offersRemoval(.damaged(reason: "no-manifest")))
    #expect(!InstanceText.offersRemoval(.newLayout))

    let busy = EngineRefusal(status: 81, lastError: "error: instance: busy: vm.lock is held")
    #expect(InstanceText.refusedStart(busy)?.contains("still using") == true)
    #expect(InstanceText.refusedStart(EngineRefusal(status: 81, lastError: "error: instance: old-layout: x"))
      == InstanceText.cannotStart(.oldLayout))
    #expect(InstanceText.refusedStart(EngineRefusal(status: 81, lastError: nil)) != nil)
    #expect(InstanceText.refusedStart(EngineRefusal(status: 80, lastError: nil)) == nil)
  }

  @Test func aSignedCopyNeverPointsAtAKeyChoiceItLacks() {
    let made = InstanceState.Boot.green(key: "a")
    let now = InstanceState.Boot.green(key: "b")
    #expect(InstanceText.otherBoot(made: made, now: made, canChooseKey: false) == nil)
    #expect(InstanceText.otherBoot(made: .orange, now: .orange, canChooseKey: false) == nil)
    let signed = InstanceText.otherBoot(made: made, now: now, canChooseKey: false)
    #expect(signed?.contains("this copy can't open it") == true)
    #expect(signed?.contains("Choose") == false)
    let development = InstanceText.otherBoot(made: made, now: now, canChooseKey: true)
    #expect(development?.contains("Choose the original key in Runtime") == true)
    #expect(InstanceText.otherBoot(made: .orange, now: now, canChooseKey: false)?.contains("developer engine") == true)
    #expect(InstanceText.otherBoot(made: made, now: .orange, canChooseKey: true)?.contains("release engine") == true)
  }
}
