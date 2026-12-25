import Foundation
import Testing

@testable import GameControls

#if canImport(Darwin)
@Suite("Profile store")
struct ProfileStoreTests {
  private let root: URL
  private let package = "org.example.game"

  init() throws {
    root = FileManager.default.temporaryDirectory.appending(
      path: "profiles-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  /// Not created yet, as on a first run.
  private var folder: URL { root.appending(path: "Controls", directoryHint: .isDirectory) }

  private func makeStore(bundled: [String: ControlProfile] = [:]) -> ProfileStore {
    ProfileStore(folder: folder, bundled: bundled)
  }

  private func profile(_ name: String) -> ControlProfile {
    ControlProfile(name: name, controls: [tapButton("a", 0.5, 0.5, .key(1))])
  }

  private func contents() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  private func write(_ text: String, as name: String) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: folder.appending(path: name))
  }

  private func remove() { try? FileManager.default.removeItem(at: root) }

  /// Unsaved changes are kept in a folder inside the profiles' own.
  @Test func draftsInsideTheFolderAreNotProfiles() throws {
    defer { remove() }
    let store = makeStore()
    let drafts = ProfileStore(
      folder: folder.appending(path: "Drafts", directoryHint: .isDirectory), bundled: [:])
    try store.save(profile("Saved"), for: package)
    try drafts.save(profile("Draft"), for: package)
    try drafts.save(profile("Other"), for: "org.example.other")

    #expect(try store.packages() == [package])
    #expect(try store.userProfile(for: package)?.name == "Saved")
    #expect(try drafts.userProfile(for: package)?.name == "Draft")
    #expect(try store.userProfile(for: "Drafts") == nil)

    // A draft is used once, and taking it leaves the profile alone.
    #expect(try drafts.delete(for: package))
    #expect(try drafts.userProfile(for: package) == nil)
    #expect(try store.userProfile(for: package)?.name == "Saved")
    #expect(try contents() == ["Drafts", "\(package).json"])
  }

  @Test func startsEmpty() throws {
    defer { remove() }
    #expect(try makeStore().packages().isEmpty)
    #expect(try makeStore().userProfile(for: package) == nil)
    #expect(try makeStore().profile(for: package) == nil)
    #expect(try !makeStore().delete(for: package))
  }

  @Test func savesLoadsAndReplaces() throws {
    defer { remove() }
    let store = makeStore()
    try store.save(profile("One"), for: package)
    #expect(try store.userProfile(for: package) == profile("One"))
    try store.save(profile("Two"), for: package)
    #expect(try store.userProfile(for: package) == profile("Two"))
    // No temporary file stays behind.
    #expect(try contents() == ["org.example.game.json"])
  }

  @Test func packageCaseSurvivesCopyReplacementAndDeletion() throws {
    defer { remove() }
    let store = makeStore()
    let other = "org.example.Game"
    try store.save(profile("One"), for: package)
    #expect(try store.userProfile(for: other) == nil)
    #expect(try !store.delete(for: other))
    try store.duplicate(from: package, to: other)
    try store.save(profile("Two"), for: other)
    #expect(try store.userProfile(for: package) == profile("One"))
    #expect(try store.packages() == [other, package])
    #expect(try store.delete(for: package))
    #expect(try makeStore().userProfile(for: other) == profile("Two"))
    try store.save(profile("Three"), for: package)
    #expect(try store.delete(for: other))
    #expect(try store.userProfile(for: package) == profile("Three"))
  }

  @Test func listsOnlyProfiles() throws {
    defer { remove() }
    let store = makeStore()
    try store.save(profile("B"), for: "b.game")
    try store.save(profile("A"), for: "a.game")
    try write("", as: "notes.txt")
    try write("", as: ".hidden.json")
    try write("damaged", as: "c.game.json")
    #expect(try store.packages() == ["a.game", "b.game", "c.game"])
  }

  @Test func userProfileWinsOverTheBundledOne() throws {
    defer { remove() }
    let store = makeStore(bundled: [package: profile("Shipped")])
    #expect(
      try store.profile(for: package)
        == ResolvedProfile(profile: profile("Shipped"), origin: .preset))
    #expect(try store.userProfile(for: package) == nil)
    #expect(try store.profile(for: "other.game") == nil)

    try store.save(profile("Mine"), for: package)
    #expect(
      try store.profile(for: package) == ResolvedProfile(profile: profile("Mine"), origin: .user))

    #expect(try store.delete(for: package))
    #expect(try store.profile(for: package)?.origin == .preset)
  }

  @Test func duplicatesWithoutOverwritingByAccident() throws {
    defer { remove() }
    let store = makeStore(bundled: ["shipped.game": profile("Shipped")])
    #expect(throws: ProfileStoreError.missing(package)) {
      try store.duplicate(from: package, to: "copy.game")
    }
    try store.save(profile("Mine"), for: package)
    try store.duplicate(from: package, to: "copy.game")
    #expect(try store.userProfile(for: "copy.game") == profile("Mine"))

    #expect(throws: ProfileStoreError.alreadyExists("copy.game")) {
      try store.duplicate(from: "shipped.game", to: "copy.game")
    }
    try store.duplicate(from: "shipped.game", to: "copy.game", replacing: true)
    #expect(try store.userProfile(for: "copy.game") == profile("Shipped"))
  }

  @Test func exportsAndImportsOneFile() throws {
    defer { remove() }
    let store = makeStore()
    let file = root.appending(path: "shared.json")
    #expect(throws: ProfileStoreError.missing(package)) {
      try store.exportProfile(for: package, to: file)
    }
    try store.save(profile("Mine"), for: package)
    try store.exportProfile(for: package, to: file)
    let imported = try store.importProfile(from: file, for: "friend.game")
    #expect(imported == profile("Mine"))
    #expect(try store.userProfile(for: "friend.game") == profile("Mine"))
  }

  @Test func badImportChangesNothing() throws {
    defer { remove() }
    let store = makeStore()
    try store.save(profile("Mine"), for: package)
    let file = root.appending(path: "bad.json")
    try Data("{\"version\": 9}".utf8).write(to: file)
    #expect(throws: ProfileError.unsupportedVersion(9)) {
      try store.importProfile(from: file, for: package)
    }
    #expect(try store.userProfile(for: package) == profile("Mine"))
  }

  @Test func refusesToSaveAnInvalidProfile() throws {
    defer { remove() }
    let store = makeStore()
    try store.save(profile("Good"), for: package)
    let bad = ControlProfile(name: "Bad", controls: [tapButton("a", 2, 0, .key(1))])
    #expect(throws: ProfileError.self) { try store.save(bad, for: package) }
    #expect(try store.userProfile(for: package) == profile("Good"))
  }

  @Test func leavesANewerFileAlone() throws {
    defer { remove() }
    let store = makeStore(bundled: [package: profile("Shipped")])
    let newer = "{\"version\": 3}"
    try write(newer, as: "org.example.game.json")
    // It is an error, not a reason to fall back to the bundled profile.
    #expect(throws: ProfileError.unsupportedVersion(3)) { try store.profile(for: package) }
    #expect(throws: ProfileError.unsupportedVersion(3)) {
      try store.save(profile("Mine"), for: package)
    }
    let kept = try Data(contentsOf: folder.appending(path: "org.example.game.json"))
    #expect(kept == Data(newer.utf8))
    #expect(try store.delete(for: package))
  }

  @Test func savingRepairsADamagedFile() throws {
    defer { remove() }
    let store = makeStore()
    try write("damaged", as: "org.example.game.json")
    #expect(throws: ProfileError.self) { try store.userProfile(for: package) }
    try store.save(profile("Mine"), for: package)
    #expect(try store.userProfile(for: package) == profile("Mine"))
  }

  /// Reading a pipe would wait for a writer on the main thread, for ever.
  @Test(.timeLimit(.minutes(1))) func refusesWhatIsNotAPlainSmallFile() throws {
    defer { remove() }
    let store = makeStore()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "\(package).json")
    #expect(mkfifo(file.path, 0o600) == 0)
    #expect(throws: ProfileError.tooLarge) { try store.userProfile(for: package) }
    // Saving puts a good file in its place, as for any damaged one.
    try store.save(profile("Mine"), for: package)
    #expect(try store.userProfile(for: package) == profile("Mine"))

    try FileManager.default.removeItem(at: file)
    try write(String(repeating: " ", count: ControlLimits.fileBytes + 1), as: "\(package).json")
    #expect(throws: ProfileError.tooLarge) { try store.userProfile(for: package) }
  }

  @Test(arguments: ["", ".", "..", "../escape", "a/b", ".hidden", "a..b", "café.game", "a b"])
  func refusesNamesThatAreNotPackages(name: String) {
    defer { remove() }
    let store = makeStore()
    #expect(throws: ProfileStoreError.badPackage(name)) {
      try store.save(profile("x"), for: name)
    }
    #expect(throws: ProfileStoreError.badPackage(name)) { try store.profile(for: name) }
    #expect(throws: ProfileStoreError.badPackage(name)) { try store.delete(for: name) }
  }
}
#endif

@Suite("Presets")
struct PresetTests {
  @Test(arguments: ControlPresets.all.map(\.id))
  func presetIsValid(id: String) throws {
    let preset = try #require(ControlPresets.all.first { $0.id == id })
    let data = try preset.profile.fileData()
    #expect(try ControlProfile.load(from: data) == preset.profile)
    #expect(!preset.profile.controls.isEmpty)
    #expect(preset.title == preset.profile.name)
    #expect(preset.profile.warnings(toggleKey: 50).isEmpty)
  }

  @Test func shipsNothingForParticularPackages() {
    #expect(ControlPresets.bundled.isEmpty)
    #expect(Set(ControlPresets.all.map(\.id)).count == ControlPresets.all.count)
  }

  @Test func arrowsSwipeTheirOwnWay() throws {
    var rig = try Rig(ControlPresets.arrowSwipes.profile.controls)
    var up = rig.send(.keyDown(126), at: 0)
    up += rig.run(seconds: 0.5)
    #expect(up.events.first == .down(500, 250))
    #expect(up.events.last == .up(500, 150))
    var right = rig.send(.keyDown(124))
    right += rig.run(seconds: 0.5)
    #expect(right.events.last == .up(600, 250))
  }
}
