import AppLaunchers
import Testing

@Suite("Settled launchers")
struct SettledLaunchersTests {
  private var settled = SettledLaunchers()

  private func app(_ name: String, label: String = "App", version: Int64 = 1) -> LauncherApp {
    LauncherApp(owner: .attached, package: name, activity: ".Main", label: label, versionCode: version)
  }

  @Test mutating func onlyChangedAppsNeedWork() {
    let apps = [app("notes"), app("maps"), app("chess")]
    #expect(settled.changed(in: apps) == apps)
    settled.settle(apps[0])
    settled.settle(apps[1])
    // The third one failed, so it is tried again.
    #expect(settled.changed(in: apps) == [apps[2]])
    settled.settle(apps[2])
    #expect(settled.changed(in: apps) == [])
    let updated = [app("notes", version: 2), app("maps", label: "Atlas"), apps[2]]
    #expect(settled.changed(in: updated) == Array(updated.prefix(2)))
  }

  @Test mutating func aRemovedAppStartsOver() {
    settled.settle(app("notes"))
    #expect(settled.changed(in: []) == [])
    #expect(settled.changed(in: [app("notes")]) == [app("notes")])
  }

  @Test mutating func reinstallChecksEveryActivityEvenAtTheSameVersion() {
    let notes = app("notes")
    let edit = LauncherApp(owner: .attached, package: "notes", activity: ".Edit", label: "Edit", versionCode: 1)
    let apps = [notes, app("maps"), edit]
    for app in apps { settled.settle(app) }
    let previous = settled.installation(of: "notes")
    let maps = settled.installation(of: "maps")
    settled.installed("notes")
    #expect(settled.installation(of: "notes") != previous)
    #expect(settled.installation(of: "maps") == maps)
    #expect(settled.changed(in: apps) == [notes, edit])
    settled.settle(notes)
    #expect(settled.changed(in: apps) == [edit])
    settled.settle(edit)
    #expect(settled.changed(in: apps).isEmpty)
  }

  @Test mutating func appsWithoutAVersionAreAlwaysChecked() {
    settled.settle(app("notes", version: 0))
    #expect(settled.changed(in: [app("notes", version: 0)]) == [app("notes", version: 0)])
  }
}
