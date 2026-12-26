import AppLaunchers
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

  @Test func theOtherInstancesCountTogether() {
    let installed = InstalledLaunchers([
      item(home), item(home, "notes.Edit"), item(work), item(.attached),
    ])
    #expect(installed.count(besides: home) == 2)
    #expect(installed.count(besides: .instance(UUID())) == 4)
  }
}
