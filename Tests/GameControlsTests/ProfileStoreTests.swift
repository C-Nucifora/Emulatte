import Foundation
import Testing
import TestSupport

@testable import GameControls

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

  @Test func savingANewLabelAndKeyKeepsTheOriginalPlacement() throws {
    defer { remove() }
    let store = makeStore()
    let original = ControlProfile(name: "Game", controls: [joystick(), pinchControl()])
    try store.save(original, for: package)
    let url = folder.appending(path: "\(package).json")
    let bytes = try Data(contentsOf: url)
    let loaded = try #require(try store.userProfile(for: package))
    var engine = ControlEngine()
    _ = try engine.load(loaded)
    for width in [1600.0, 400, 100, 1600] {
      _ = engine.setDisplaySize(width: width, height: 800)
    }
    #expect(try engine.profile.fileData() == bytes)
    #expect(try Data(contentsOf: url) == bytes)
    _ = engine.setDisplaySize(width: 100, height: 800)
    var edited = engine.profile
    edited.controls[0].label = "Steer"
    edited.controls[1].setBindings([.key(Keys.e)], for: .zoomIn)
    try store.save(edited, for: package)
    var restored = try #require(try store.userProfile(for: package))
    restored.controls[0].label = original.controls[0].label
    restored.controls[1].setBindings(original.controls[1].bindings(for: .zoomIn), for: .zoomIn)
    #expect(try restored.fileData() == bytes)
  }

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

    // Reopening after a crash still finds the draft. Only a decision in the
    // editor should remove it, leaving the profile and the other app alone.
    let opened = try #require(try drafts.openProfile(for: package))
    #expect(try drafts.openProfile(for: package)?.profile == opened.profile)
    #expect(try drafts.updateDraft(nil, for: package, replacing: opened))
    #expect(try drafts.userProfile(for: package) == nil)
    #expect(try drafts.userProfile(for: "org.example.other") == profile("Other"))
    #expect(try store.userProfile(for: package)?.name == "Saved")
    #expect(try contents() == ["Drafts", "\(package).json"])
  }

  @Test(arguments: ["Changed", "Original"])
  func anotherActivityCanReplaceTheDraftEvenWithIdenticalContents(name: String) throws {
    defer { remove() }
    let first = makeStore()
    let second = makeStore()
    try first.save(profile("Original"), for: package)
    let opened = try #require(try first.openProfile(for: package))
    let other = try #require(try second.openProfile(for: package))
    #expect(try second.updateDraft(profile(name), for: package, replacing: other))
    #expect(try !first.updateDraft(nil, for: package, replacing: opened))
    #expect(try !first.updateDraft(profile("Older"), for: package, replacing: opened))
    #expect(try first.userProfile(for: package) == profile(name))
  }

  @Test func onlyAnEmptySlotCanTakeADraftWithoutAPreviousRead() throws {
    defer { remove() }
    let drafts = makeStore()
    #expect(try !drafts.updateDraft(nil, for: package, replacing: nil))
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(try drafts.updateDraft(profile("First"), for: package, replacing: nil))
    #expect(try !drafts.updateDraft(profile("Second"), for: package, replacing: nil))
    #expect(try !drafts.updateDraft(nil, for: package, replacing: nil))
    #expect(try drafts.userProfile(for: package) == profile("First"))
  }

  @Test func anUnreadableDraftSurvivesCleanupAndForcedClose() throws {
    defer { remove() }
    let drafts = makeStore()
    try drafts.save(profile("Original"), for: package)
    let opened = try #require(try drafts.openProfile(for: package))
    let file = folder.appending(path: package + ".json")
    try Data("damaged".utf8).write(to: file)
    #expect(throws: ProfileError.self) { try drafts.openProfile(for: package) }
    #expect(throws: ProfileError.self) {
      try drafts.updateDraft(nil, for: package, replacing: opened)
    }
    #expect(try !drafts.updateDraft(profile("New"), for: package, replacing: nil))
    #expect(try Data(contentsOf: file) == Data("damaged".utf8))
  }

  @Test func anInPlaceEditDoesNotCountAsTheDraftThatWasRead() throws {
    defer { remove() }
    let drafts = makeStore()
    try drafts.save(profile("Original"), for: package)
    let opened = try #require(try drafts.openProfile(for: package))
    try profile("Revised").fileData().write(to: folder.appending(path: package + ".json"))
    #expect(try !drafts.updateDraft(nil, for: package, replacing: opened))
    #expect(try drafts.userProfile(for: package) == profile("Revised"))
  }

  @Test func aSavedProfileWinsARaceWithLegacyMigration() throws {
    defer { remove() }
    let migrating = makeStore()
    #expect(try migrating.userProfile(for: package) == nil)
    try makeStore().save(profile("Saved"), for: package)
    #expect(throws: ProfileStoreError.alreadyExists(package)) {
      try migrating.save(profile("Legacy"), for: package, replacing: false)
    }
    #expect(try migrating.userProfile(for: package) == profile("Saved"))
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

  @Test(arguments: [#"{"key":49,"gamepad":"b"}"#, #"{"keyCode":13,"controller":"a"}"#])
  func refusesABindingWithAnExtraField(_ binding: String) throws {
    defer { remove() }
    let store = makeStore()
    try store.save(profile("Mine"), for: package)
    let file = root.appending(path: "bad.json")
    let json = """
      {"version":2,"name":"Imported","controls":[
        {"id":"jump","label":"Jump","type":"tap","at":{"x":0,"y":1},"bindings":[\(binding)]}
      ]}
      """
    try Data(json.utf8).write(to: file)
    #expect(throws: ProfileError.self) { try store.importProfile(from: file, for: package) }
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
    let newer = "{\"version\": 4}"
    try write(newer, as: "org.example.game.json")
    // It is an error, not a reason to fall back to the bundled profile.
    #expect(throws: ProfileError.unsupportedVersion(4)) { try store.profile(for: package) }
    #expect(throws: ProfileError.unsupportedVersion(4)) {
      try store.save(profile("Mine"), for: package)
    }
    let kept = try Data(contentsOf: folder.appending(path: "org.example.game.json"))
    #expect(kept == Data(newer.utf8))
    #expect(try store.delete(for: package))
  }

  @Test func aLargeNewerProfileCannotBeReplacedWithoutRecovery() throws {
    defer { remove() }
    let store = makeStore()
    let newer = #"{"version": 4}"# + String(repeating: " ", count: ControlLimits.fileBytes)
    try write(newer, as: "\(package).json")
    #expect(throws: ProfileError.tooLarge) { try store.save(profile("Mine"), for: package) }
    #expect(try Data(contentsOf: folder.appending(path: "\(package).json")) == Data(newer.utf8))
  }

  @Test(arguments: [63, 64], [false, true])
  func aScanLimitCannotAuthorizeRepair(depth: Int, padded: Bool) throws {
    defer { remove() }
    let store = makeStore()
    let nested = String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)
    var newer = #"{"future":\#(nested),"version":4}"#
    if padded { newer += String(repeating: " ", count: ControlLimits.fileBytes - newer.utf8.count) }
    try write(newer, as: "\(package).json")
    let refusal: ProfileError = depth == 63 ? .unsupportedVersion(4) : .tooDeep
    #expect(throws: refusal) { try store.save(profile("Mine"), for: package) }
    #expect(try Data(contentsOf: folder.appending(path: "\(package).json")) == Data(newer.utf8))
  }

  @Test func exportingAProfileLeavesNestedDraftsAlone() throws {
    defer { remove() }
    let store = makeStore()
    try store.save(profile("Saved"), for: package)
    let drafts = folder.appending(path: "Drafts", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
    let target = drafts.appending(component: "\(package).json")
    let original = Data(repeating: 32, count: ControlLimits.fileBytes + 1)
    try original.write(to: target)
    let alias = root.appending(path: "Alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: drafts)
    for location in [drafts, alias] {
      #expect(throws: ProfileStoreError.exportToProfile) {
        try store.exportProfile(for: package, to: location.appending(component: "\(package).json"))
      }
    }
    #expect(try Data(contentsOf: target) == original)
  }

  @Test func aBrokenDraftFolderStillAllowsExternalBackups() throws {
    defer { remove() }
    let store = makeStore()
    try store.save(profile("Saved"), for: package)
    let drafts = folder.appending(path: "Drafts")
    try FileManager.default.createSymbolicLink(at: drafts, withDestinationURL: drafts)
    let backup = root.appending(component: "\(package).json")
    try store.exportProfile(for: package, to: backup)
    #expect(try ProfileStore.read(from: backup) == profile("Saved"))
  }

  @Test func savingRepairsADamagedFile() throws {
    defer { remove() }
    let store = makeStore()
    try write("damaged", as: "org.example.game.json")
    #expect(throws: ProfileError.self) { try store.userProfile(for: package) }
    try store.save(profile("Mine"), for: package)
    #expect(try store.userProfile(for: package) == profile("Mine"))
  }

  /// Both reading and saving inspect the pipe. If either opens it in blocking
  /// mode the test can give up, though it cannot interrupt the open syscall.
  @Test(.timeLimit(.minutes(1))) func refusesWhatIsNotAPlainSmallFile() async throws {
    defer { remove() }
    let store = makeStore()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(path: "\(package).json")
    try #require(mkfifo(file.path, 0o600) == 0)
    let mine = profile("Mine")
    let package = self.package
    let read = try await bounded {
      try await withCheckedThrowingContinuation { done in // test-wait-ok Bounded, and another thread blocks.
        Thread.detachNewThread {
          let read = Result { try store.userProfile(for: package) }
          // Saving puts a good file in its place, as for any damaged one.
          done.resume(with: Result {
            try store.save(mine, for: package)
            return read
          })
        }
      }
    }
    #expect(throws: ProfileError.tooLarge) { try read.get() }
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

@Suite("Starting layouts")
struct PresetTests {
  @Test(arguments: [9.0 / 21, 1, 32.0 / 9], ControlPresets.all.map(\.id))
  func fitsPictureAndRoundTrips(aspect: Double, id: String) throws {
    let preset = try #require(ControlPresets.all.first { $0.id == id })
    let profile = preset.profile(aspect: aspect)
    #expect(try ControlProfile.load(from: profile.fileData()) == profile)
    #expect(!profile.controls.isEmpty)
    #expect(preset.title == profile.name)
    #expect(profile.warnings(toggleKey: ControlsSession.defaultToggleKey).isEmpty)
    for control in profile.controls {
      for (_, point) in control.handles(aspect: aspect) {
        #expect((0...1).contains(point.x))
        #expect((0...1).contains(point.y))
      }
      switch control.kind {
      case .joystick(let stick):
        let dx = stick.radius / aspect
        #expect(stick.center.x >= dx && stick.center.x + dx <= 1)
        #expect(stick.center.y >= stick.radius && stick.center.y + stick.radius <= 1)
        #expect(stick.radius == 0.12 * min(aspect, 1))
      case .mouseLook(let look):
        #expect(look.region.x >= 0 && look.region.x + look.region.width <= 1)
        #expect(look.region.y >= 0 && look.region.y + look.region.height <= 1)
      case .swipe(let swipe):
        #expect(swipe.distance == 0.2 * min(aspect, 1))
      default: break
      }
    }
  }

  @Test(arguments: [20.0 / 9, 16.0 / 9])
  func turningAWidePicturePreservesStickTravel(aspect: Double) throws {
    let directions = [
      (Keys.a, -120.0, 0.0), (Keys.d, 120.0, 0.0),
      (Keys.w, 0.0, -120.0), (Keys.s, 0.0, 120.0),
    ]
    for layout in [ControlPresets.movementAndLook, ControlPresets.movementAndSkills] {
      var engine = ControlEngine()
      let short = 1000 / aspect
      _ = engine.setDisplaySize(width: 1000, height: short)
      let original = layout.profile(aspect: aspect)
      let bytes = try original.fileData()
      _ = try engine.load(original)
      _ = engine.setDisplaySize(width: short, height: 1000)
      for (index, direction) in directions.enumerated() {
        let (key, dx, dy) = direction
        let time = Double(index)
        let start = try #require(engine.handle(.keyDown(key), at: time).updates.first)
        let end = try #require(engine.handle(.tick, at: time + 0.2).updates.last)
        #expect(abs(end.x - start.x - dx) < 1e-9)
        #expect(abs(end.y - start.y - dy) < 1e-9)
        _ = engine.handle(.keyUp(key), at: time + 0.3)
      }
      #expect(try engine.profile.fileData() == bytes)
      _ = engine.setDisplaySize(width: 1000, height: short)
      #expect(try engine.profile.fileData() == bytes)
      let start = try #require(engine.handle(.keyDown(Keys.a), at: 4).updates.first)
      #expect(abs(start.x - 0.22 * short) < 1e-9)
    }
  }

  @Test(arguments: [9.0 / 21, 1, 32.0 / 9])
  func padSpacingUsesTheShortSide(aspect: Double) throws {
    let pad = ControlPresets.directionPad.profile(aspect: aspect)
    func position(_ id: String) throws -> ControlPoint {
      let button = try #require(pad.controls.first { $0.id == id })
      return try #require(button.handles(aspect: aspect).first?.1)
    }
    let up = try position("up")
    let down = try position("down")
    let left = try position("left")
    let right = try position("right")
    let span = 0.24 * min(aspect, 1)
    #expect(up.x == down.x && left.y == right.y)
    #expect(abs((right.x - left.x) * aspect - span) < 1e-10)
    #expect(abs(down.y - up.y - span) < 1e-10)
    #expect(right.x < 0.5 && up.y > 0.5)
    let first = try position("button-1")
    let second = try position("button-2")
    #expect(first.x > 0.5 && second.x > first.x && second.y < first.y)
  }

  @Test func motionSupportDeterminesWhetherSteeringIsOffered() {
    let basic = ControlPresets.available(hasMotion: false)
    #expect(
      basic.map(\.id) == [
        "movement-look", "direction-pad", "movement-skills", "two-buttons", "arrow-swipes",
      ])
    #expect(
      ControlPresets.available(hasMotion: true).map(\.id) == basic.map(\.id) + ["tilt-steering"])
  }

  @Test func shortcutDescriptionsUseTheBoundLetterKeys() {
    for layout in ControlPresets.all {
      var letters: [UInt16] = []
      let summary = layout.summary { code in
        letters.append(code)
        return "key-\(code)"
      }
      let bindings = layout.profile.controls.flatMap(\.allBindings)
      let expected = bindings.compactMap { binding -> UInt16? in
        guard case .key(let code) = binding, code < 48 else { return nil }
        return code
      }
      #expect(letters.sorted() == expected.sorted())
      #expect(!summary.isEmpty)
      for code in letters { #expect(summary.contains("key-\(code)")) }
    }
  }

  @Test func narrowPicturesRespectTheProfileMinimum() throws {
    let profile = ControlPresets.movementAndLook.profile(aspect: 0.025)
    let move = try #require(profile.controls.first)
    guard case .joystick(let stick) = move.kind else {
      Issue.record("Expected a joystick")
      return
    }
    #expect(stick.radius == ControlLimits.joystickRadius.lowerBound)
    #expect(stick.center.x >= stick.radius / 0.025)
    #expect(stick.center.y + stick.radius <= 1)
    for layout in ControlPresets.all { try layout.profile(aspect: 64.0 / 8192).validate() }
  }

  @Test func padAndSkillsAllowMovementWhilePressingButtons() throws {
    var pad = try Rig(ControlPresets.directionPad.profile(aspect: 2).controls)
    #expect(pad.send(.keyDown(126)).events == [.down(110, 315)])
    #expect(pad.send(.keyDown(124)).events == [.down(170, 375)])
    #expect(pad.send(.keyDown(6)).events == [.down(850, 415)])
    #expect(pad.send(.keyDown(7)).events == [.down(935, 360)])
    #expect(pad.fingers.count == 4)

    var skills = try Rig(ControlPresets.movementAndSkills.profile(aspect: 2).controls)
    #expect(skills.send(.keyDown(13)).events == [.down(110, 375)])
    #expect(skills.send(.keyDown(38)).events == [.down(790, 410)])
    #expect(skills.send(.keyDown(40)).events == [.down(865, 375)])
    #expect(skills.send(.keyDown(37)).events == [.down(940, 410)])
    #expect(skills.fingers.count == 4)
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
