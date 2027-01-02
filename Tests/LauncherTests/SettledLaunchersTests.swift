import AppLaunchers
import Foundation
import Testing

@Suite("Settled launchers")
struct SettledLaunchersTests {
  private var settled = SettledLaunchers()

  private func app(
    _ name: String, activity: String = ".Main", label: String = "App", version: Int64 = 1,
    owner: LauncherOwner = .attached
  ) -> LauncherApp {
    LauncherApp(owner: owner, package: name, activity: activity, label: label, versionCode: version)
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

  @Test func aLaterIconReachesTheFirstActivityOfThatVersion() {
    let notes = app("notes", version: 2)
    let edit = app("notes", activity: ".Edit", version: 2)
    let share = app("notes", activity: ".Share", version: 2)
    let maps = app("maps", version: 2)
    let older = app("notes")
    let other = app("notes", version: 2, owner: .instance(UUID()))
    var pending = PendingLauncherIcons([notes, edit, share, maps, older, other])

    #expect(pending.ready(notes, hasIcon: false).isEmpty)
    #expect(pending.ready(maps, hasIcon: true) == [maps])
    #expect(pending.ready(older, hasIcon: true) == [older])
    #expect(pending.ready(other, hasIcon: true) == [other])
    #expect(pending.ready(edit, hasIcon: true) == [notes, edit])
    #expect(pending.ready(share, hasIcon: true) == [share])
  }

  @Test func failedLookupsLeaveEachLauncherToUseItsOwnIcon() {
    let notes = app("notes")
    let edit = app("notes", activity: ".Edit")
    let maps = app("maps")
    var pending = PendingLauncherIcons([notes, edit, maps])

    #expect(pending.ready(notes, hasIcon: false).isEmpty)
    #expect(pending.ready(maps, hasIcon: false) == [maps])
    #expect(pending.ready(edit, hasIcon: false) == [notes, edit])
  }
}
