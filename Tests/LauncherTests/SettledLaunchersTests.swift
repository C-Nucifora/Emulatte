import AppLaunchers
import Testing

@Suite("Settled launchers")
struct SettledLaunchersTests {
  private var settled = SettledLaunchers()

  private func app(_ name: String, label: String = "App", version: Int64 = 1) -> LauncherApp {
    LauncherApp(package: name, activity: ".Main", label: label, versionCode: version)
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

  @Test mutating func appsWithoutAVersionAreAlwaysChecked() {
    settled.settle(app("notes", version: 0))
    #expect(settled.changed(in: [app("notes", version: 0)]) == [app("notes", version: 0)])
  }
}
