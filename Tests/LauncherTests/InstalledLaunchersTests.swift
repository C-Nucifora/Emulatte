@testable import AppLaunchers
import Foundation
import Testing

@Suite("Launchers of several instances")
struct InstalledLaunchersTests {
  private let home = LauncherOwner.instance(UUID())
  private let work = LauncherOwner.instance(UUID())

  private func app(_ owner: LauncherOwner, _ activity: String = "notes.Main") -> LauncherApp {
    LauncherApp(owner: owner, package: "notes", activity: activity, label: "Notes")
  }

  private func item(
    _ owner: LauncherOwner, _ activity: String = "notes.Main", isNamed: Bool = false
  ) -> InstalledLaunchers.Item {
    .init(owner: owner, package: "notes", activity: activity, isNamed: isNamed)
  }

  @Test func onlyACompleteScanCanRuleOutAnOwnersLaunchers() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    func absent(_ read: (URL) throws -> InstalledLaunchers.Item?) -> Bool {
      InstalledLaunchers.confirmsAbsence(of: home, in: root, read: read)
    }
    #expect(absent { _ in nil })
    let folder = root.appending(component: String(repeating: "a", count: 32))
    let app = folder.appending(component: "Notes.app")
    try files.createDirectory(at: app, withIntermediateDirectories: true)
    #expect(absent { _ in item(work) })
    #expect(!absent { _ in item(home) })
    #expect(!absent { _ in nil })
    #expect(!absent { _ in throw CocoaError(.fileReadNoPermission) })
    try files.createSymbolicLink(at: root.appending(component: "link"), withDestinationURL: folder)
    #expect(!absent { _ in item(work) })
  }

  @Test(arguments: ["Notes.app", "Notes.APP", "key/Notes.APP", "key/extra/Notes.app"])
  func movedOrRenamedBundlesKeepTheWarning(_ path: String) throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    try files.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
    var inspected = 0
    let absent = InstalledLaunchers.confirmsAbsence(of: home, in: root) { _ in
      inspected += 1
      return item(home)
    }
    #expect(!absent)
    #expect(inspected == (path == "key/Notes.APP" ? 1 : 0))
  }

  @Test func oneInstanceNeverShowsItsName() {
    for installed in [InstalledLaunchers(), InstalledLaunchers([item(home)])] {
      #expect(installed.naming(app(home), instance: "Home").instanceName == nil)
      #expect(!installed.sharesPackage("notes", of: home))
    }
  }

  @Test func onlyTheLaterLauncherShowsItsInstance() {
    let first = InstalledLaunchers([item(home)])
    #expect(first.naming(app(work), instance: "Work").instanceName == "Work")
    #expect(first.sharesPackage("notes", of: work))
    #expect(first.naming(app(work, "notes.Edit"), instance: "Work").instanceName == nil)
    // The first one keeps its name when Android lists its apps again.
    let both = InstalledLaunchers([item(home), item(work, isNamed: true)])
    #expect(both.naming(app(home), instance: "Home").instanceName == nil)
  }

  @Test(arguments: ["Main", ".Main", "notes.Main"])
  func everySpellingOfAnActivityIsTheSameApp(activity: String) {
    let first = InstalledLaunchers([item(home)])
    #expect(first.naming(app(work, activity), instance: "Work").instanceName == "Work")
  }

  @Test func aNamedLauncherStaysNamedAndFollowsARename() {
    let alone = InstalledLaunchers([item(work, isNamed: true)])
    #expect(alone.naming(app(work), instance: "Office").instanceName == "Office")
    #expect(alone.sharesPackage("notes", of: work))
  }

  @Test(arguments: [("K", "\u{212A}"), ("Caf\u{E9}", "Cafe\u{301}")])
  func androidDistinguishesEquivalentSpellings(first: String, second: String) {
    let original = app(home, first)
    let replacement = app(home, "." + second)
    #expect(Set([original, replacement]).count == 2)
    #expect(original == app(home, "notes." + first))
    let installed = InstalledLaunchers([item(home, first)])
    #expect(installed.naming(app(work, second), instance: "Work").instanceName == nil)
    let both = InstalledLaunchers([item(home, first), item(home, second)])
    #expect(both.activities(of: home)["notes"]?.count == 2)
  }
}
