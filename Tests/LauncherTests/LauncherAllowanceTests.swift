import Foundation
import Testing
import TestSupport

@testable import AppLaunchers

@Suite("Launchers nobody asked for")
struct LauncherAllowanceTests {
  private func app(_ package: String, _ activity: Int = 0) -> LauncherApp {
    LauncherApp(owner: .attached, package: package, activity: ".Entry\(activity)", label: "App", versionCode: 1)
  }

  private func automatic(
    _ apps: [LauncherApp], kept: Set<LauncherApp> = [], elsewhere: Int = 0
  ) -> Set<LauncherApp> {
    let owner = LauncherOwner.instance(UUID())
    let others = (0..<elsewhere).map {
      InstalledLaunchers.Item(owner: owner, package: "other", activity: "A\($0)", isNamed: false)
    }
    // The bundles on disk include the ones to keep.
    return LauncherAllowance.automatic(
      in: apps, installed: InstalledLaunchers(others + kept.map {
        .init(owner: $0.owner, package: $0.package, activity: $0.activity, isNamed: false)
      })
    ) { kept.contains($0) }
  }

  private func automatic(_ apps: [LauncherApp], installed: InstalledLaunchers) -> Set<LauncherApp> {
    LauncherAllowance.automatic(in: apps, installed: installed) { _ in false }
  }

  @Test func ordinaryAppsAllGetOne() {
    let apps = (0..<60).map { app("com.example.app\($0)") } + [app("com.example.app0", 1)]
    #expect(automatic(apps) == Set(apps))
  }

  @Test func aPackageWithManyEntriesGetsOnlyTheFirstFew() {
    let many = (0..<500).map { app("com.example.flood", $0) }
    let other = app("com.example.notes")
    #expect(automatic(many + [other]) == Set(many.prefix(4) + [other]))
  }

  @Test func launchersThatExistStayAndCount() {
    let many = (0..<10).map { app("com.example.many", $0) }
    #expect(automatic(many, kept: Set(many.suffix(6))) == Set(many.suffix(6)))
    #expect(automatic(many, kept: [many[9]]) == Set(many.prefix(3) + [many[9]]))
  }

  @Test func inventedPackagesStopAtTheTotal() {
    let apps = (0..<5000).map { app("com.example.app\($0)") }
    #expect(automatic(apps) == Set(apps.prefix(256)))
    let kept = Set(apps.suffix(300))
    #expect(automatic(apps, kept: kept) == kept)
  }

  @Test func launchersAwaitingRemovalStillCount() {
    let owner = LauncherOwner.attached
    func installed(_ apps: [LauncherApp]) -> InstalledLaunchers {
      InstalledLaunchers(
        apps.map { .init(owner: owner, package: $0.package, activity: $0.activity, isNamed: false) })
    }
    let gone = installed((0..<256).map { app("com.example.gone\($0)") })
    #expect(automatic([app("com.example.new")], installed: gone) == [])
    let entries = installed((0..<4).map { app("com.example.many", $0) })
    #expect(automatic([app("com.example.many", 9)], installed: entries) == [])
  }

  @Test func aLauncherMadeAfterTheCountIsNotForgotten() {
    let opened = app("com.example.opened")
    let next = app("com.example.next")
    let count = InstalledLaunchers([], total: 255)
    let allowed = LauncherAllowance.automatic(in: [opened, next], installed: count) { $0 == opened }
    #expect(allowed == [opened])
  }

  @Test func theLastPlaceGoesToOneLauncher() {
    let owner = LauncherOwner.attached
    let four = (0..<4).map {
      InstalledLaunchers.Item(owner: owner, package: "many", activity: "A\($0)", isNamed: false)
    }
    #expect(LauncherAllowance.admits(app("com.example.new"), in: InstalledLaunchers(four, total: 255)))
    #expect(!LauncherAllowance.admits(app("com.example.new"), in: InstalledLaunchers(four, total: 256)))
    #expect(!LauncherAllowance.admits(app("many", 9), in: InstalledLaunchers(four)))
  }

  @Test func allInstancesShareTheTotal() {
    let apps = (0..<300).map { app("com.example.app\($0)") }
    #expect(automatic(apps, elsewhere: 200) == Set(apps.prefix(56)))
    // Its own launchers stay, even if the other instances used up the rest.
    let kept = Set(apps.suffix(3))
    #expect(automatic(apps, kept: kept, elsewhere: 256) == kept)
  }
}

@MainActor
@Suite("Latest task")
struct LatestTaskTests {
  @Test func newWorkWaitsUntilCancelledWorkHasEnded() async throws {
    let tasks = LatestTask()
    var steps: [String] = []
    let (reached, reach) = AsyncStream.makeStream(of: Void.self)
    let (released, release) = AsyncStream.makeStream(of: Void.self)
    defer { release.finish() }
    let first = tasks.run {
      // Deleting files goes on after a cancellation. A task of its own does too.
      await Task {
        reach.finish()
        for await _ in released {}
      }.value
      steps.append(Task.isCancelled ? "cancelled work ended" : "not cancelled")
    }
    try await bounded { for await _ in reached {} }
    let second = tasks.run { steps.append("new work") }
    for _ in 0..<100 { await Task.yield() }
    #expect(steps == [])
    release.finish()
    try await bounded {
      await first.value
      await second.value
    }
    #expect(steps == ["cancelled work ended", "new work"])
  }
}
