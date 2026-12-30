#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing
import TestSupport

@testable import PlayerWindows

@Suite("Launcher window persistence")
struct WindowPlacementStoreTests {
  private let app = "local.emulatte.plum/local.emulatte.plum.DisplayActivity"
  private let screen = WindowScreen(
    id: "main", visible: CGRect(x: 0, y: 0, width: 1080, height: 674))

  @Test(arguments: [true, false])
  func alwaysOnTopSurvivesTheSnapshotAndDefaultsFallback(_ enabled: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let bundle = "org.launcher.plum"
    func launcher() -> WindowPlacementStore {
      WindowPlacementStore(appID: app, bundleID: bundle, support: folder, defaults: defaults)
    }

    let file = WindowStateKeys.placementFile(for: bundle, in: folder)
    let first = launcher()
    #expect(first.load() == nil)
    let frame = CGRect(x: 490, y: 117, width: 399, height: 487)
    let original = WindowPlacement(frame: frame, screen: screen, lockedAspect: nil)
    #expect(!original.alwaysOnTop)
    // A snapshot written before the launcher offered Always on Top.
    let old = """
      {"frame":[[490,117],[399,487]],"screen":{"id":"main","visible":[[0,0],[1080,674]]}}
      """
    for opening in ["[", #"{"a":"#] {
      try Data(String(repeating: opening, count: 513).utf8).write(to: file)
      #expect(first.load() == nil)
    }
    try Data(old.utf8).write(to: file)
    #expect(first.load() == original)

    let changed = WindowPlacement(
      frame: frame, screen: screen, lockedAspect: nil, alwaysOnTop: enabled)
    first.save(changed)
    let finished = first.finish()
    try await bounded { await finished.value }
    let snapshot = try Data(contentsOf: file)
    #expect(try JSONDecoder().decode(WindowPlacement.self, from: snapshot) == changed)
    var padded = Data(old.utf8)
    padded.append(Data(repeating: 32, count: (64 << 10) - padded.count))
    try padded.write(to: file)
    #expect(launcher().load() == original)
    padded.append(32)
    try padded.write(to: file)
    #expect(launcher().load() == changed)
    #expect(try Data(contentsOf: file) == padded)
    try FileManager.default.removeItem(at: file)
    #expect(launcher().load() == changed)
    defaults.set(padded, forKey: WindowStateKeys.placement(for: app))
    #expect(launcher().load() == nil)
    #expect(defaults.data(forKey: WindowStateKeys.placement(for: app)) == padded)
  }

  @Test func customDensityBelongsToTheAppAndPreservesItsLockedFrame() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func launcher(_ id: String) -> WindowPlacementStore {
      WindowPlacementStore(appID: id, bundleID: id, support: folder, defaults: defaults)
    }

    let frame = CGRect(x: 490, y: 117, width: 399, height: 487)
    let aspect = CGSize(width: 399, height: 459)
    var placement = WindowPlacement(frame: frame, screen: screen, lockedAspect: aspect)
    placement.interfaceSize = InterfaceSize(dpi: "287")
    let first = launcher("org.launcher.plum")
    first.save(placement)
    let finished = first.finish()
    try await bounded { await finished.value }
    #expect(launcher("org.launcher.lime").load() == nil)
    let saved = try #require(launcher("org.launcher.plum").load())
    #expect(saved.interfaceSize?.density(scale: 2) == 287)
    #expect(saved.lockedAspect == aspect)
    #expect(saved.restoredFrame(screens: [screen], main: screen, titleHeight: 28) == frame)
  }

  @Test func twoLaunchersRestoreTheirOwnBoundsAfterAChangeOfDisplays() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func launcher(_ name: String) -> WindowPlacementStore {
      WindowPlacementStore(
        appID: name + "/.Main", bundleID: "org.launcher." + name, support: folder, defaults: defaults)
    }

    let left = WindowScreen(id: "left", visible: CGRect(x: -1600, y: 0, width: 1600, height: 1200))
    let above = WindowScreen(id: "above", visible: CGRect(x: 0, y: 900, width: 1440, height: 1000))
    let plum = WindowPlacement(
      frame: CGRect(x: -1540, y: 492, width: 360, height: 668), screen: left, lockedAspect: nil)
    let lime = WindowPlacement(
      frame: CGRect(x: 70, y: 910, width: 540, height: 988), screen: above,
      lockedAspect: CGSize(width: 9, height: 16))
    for (name, placement) in [("plum", plum), ("lime", lime)] {
      let store = launcher(name)
      store.save(placement)
      let finished = store.finish()
      try await bounded { await finished.value }
    }
    defaults.removePersistentDomain(forName: suite)
    let scaled = WindowScreen(id: left.id, visible: CGRect(x: -1200, y: 20, width: 1200, height: 830))
    let screens = [screen, scaled]
    let first = try #require(launcher("plum").load())
    let second = try #require(launcher("lime").load())
    #expect(first == plum)
    #expect(second == lime)
    let restored = try #require(first.restoredFrame(screens: screens, main: screen, titleHeight: 28))
    #expect(restored == CGRect(x: -1140, y: 142, width: 360, height: 668))
    let content = CGSize(width: restored.width, height: restored.height - 28)
    let standard = DisplayMode(points: content, scale: 1, rate: 60)
    let retina = DisplayMode(points: content, scale: 2, rate: 60)
    #expect(standard.width == 360 && standard.height == 640)
    #expect(retina.width == 720 && retina.height == 1280)
    let fallback = try #require(second.restoredFrame(screens: screens, main: screen, titleHeight: 28))
    #expect(fallback == CGRect(x: 359, y: 0, width: 363, height: 674))
  }

  @Test func removingAPlacementTrashesOnlyItsSnapshotAndClearsBothFallbacks() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let file = WindowStateKeys.placementFile(for: suite, in: folder)
    let other = WindowStateKeys.placementFile(for: "other", in: folder)
    let trash = folder.appending(path: "Trash")
    try Data("mine".utf8).write(to: file)
    try Data("other".utf8).write(to: other)
    let current = WindowStateKeys.placement(for: app)
    let legacy = "NSWindow Frame " + WindowStateKeys.legacyFrame(for: suite)
    defaults.set("frame", forKey: current)
    defaults.set("frame", forKey: legacy)
    defaults.set(true, forKey: WindowStateKeys.usesGameControls)
    try WindowPlacementStore.forget(appID: app, bundleID: suite, support: folder, defaults: defaults) {
      try FileManager.default.moveItem(at: $0, to: trash)
    }
    #expect(try Data(contentsOf: trash) == Data("mine".utf8))
    #expect(try Data(contentsOf: other) == Data("other".utf8))
    #expect(defaults.object(forKey: current) == nil && defaults.object(forKey: legacy) == nil)
    #expect(defaults.bool(forKey: WindowStateKeys.usesGameControls))
  }

  /// The clean-up can be stopped during a look at the disk or during the move.
  @Test(arguments: [0, 1])
  func aStoppedRemovalChangesNothingMore(_ allowed: Int) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try Data("mine".utf8).write(to: WindowStateKeys.placementFile(for: suite, in: folder))
    let key = WindowStateKeys.placement(for: app)
    defaults.set("frame", forKey: key)
    var asked = 0
    var moved = 0
    #expect(throws: CancellationError.self) {
      try WindowPlacementStore.forget(
        appID: app, bundleID: suite, support: folder, defaults: defaults,
        isCurrent: {
          asked += 1
          return asked <= allowed
        }, trash: { _ in moved += 1 })
    }
    #expect(moved == allowed && defaults.object(forKey: key) != nil)
  }

  @Test func nextLauncherSeesFinalFrameEvenWithStaleOrMissingDefaults() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func launcher(_ bundle: String = "org.launcher.plum") -> WindowPlacementStore {
      WindowPlacementStore(appID: app, bundleID: bundle, support: folder, defaults: defaults)
    }

    let first = WindowPlacement(
      frame: CGRect(x: 388, y: 21, width: 303, height: 567), screen: screen, lockedAspect: nil)
    let resized = WindowPlacement(
      frame: CGRect(x: 490, y: 117, width: 399, height: 487), screen: screen,
      lockedAspect: CGSize(width: 399, height: 459), interfaceSize: .larger)
    let key = WindowStateKeys.placement(for: app)
    let old = try JSONEncoder().encode(first)
    defaults.set(old, forKey: key)
    let original = launcher()
    #expect(original.load() == first)
    original.save(first)
    original.save(resized)
    let finished = original.finish()
    try await bounded { await finished.value }

    let file = WindowStateKeys.placementFile(for: "org.launcher.plum", in: folder)
    let snapshot = try Data(contentsOf: file)
    #expect(try JSONDecoder().decode(WindowPlacement.self, from: snapshot) == resized)

    defaults.set(old, forKey: key)
    #expect(launcher().load() == resized)
    defaults.removeObject(forKey: key)
    #expect(launcher("org.launcher.lime").load() == nil)
    let saved = try #require(launcher().load())
    #expect(saved == resized)
    let frame = try #require(saved.restoredFrame(screens: [screen], main: screen, titleHeight: 28))
    let mode = DisplayMode(
      points: CGSize(width: frame.width, height: frame.height - 28), scale: 1, rate: 60)
    #expect(mode.width == 399 && mode.height == 459)

    try Data("incomplete".utf8).write(to: file)
    defaults.set(old, forKey: key)
    #expect(launcher().load() == first)
  }
}
