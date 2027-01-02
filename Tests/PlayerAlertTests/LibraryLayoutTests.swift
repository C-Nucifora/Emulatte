import AppKit
import AppLaunchers
import SwiftUI
import Testing

@testable import Emulatte
@testable import PlayerCore

@MainActor
struct LibraryLayoutTests {
  @Test func eachUnfinishedDownloadKeepsItsOwnCleanupWarning() throws {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    model.reportUnfinishedFile("First path")
    let first = try #require(model.failures.first)
    model.reportUnfinishedFile("Second path")
    #expect(model.failures == [first])
    model.dismissFailure(first)
    #expect(model.failures.map(\.message) == ["Second path"])
    model.dismissFailure(first)
    let second = try #require(model.failures.first)
    model.dismissFailure(second)
    #expect(model.failures.isEmpty)
  }

  @Test func ordinaryFailuresCanArriveWhileCleanupAdviceIsOnScreen() throws {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    model.reportUnfinishedFile("Saved path")
    let warning = try #require(model.failures.first)
    let failure = LibraryFailure("Couldn’t send the files", "No file was sent.")
    model.error = failure
    #expect(model.failures == [failure, warning])
    model.dismissFailure(warning)
    #expect(model.failures == [failure])
    model.reportUnfinishedFile("Next path")
    model.dismissFailure(failure)
    #expect(model.failures.map(\.message) == ["Next path"])
  }

  @Test func pausingDuringARefreshSchedulesOneFreshListOnResume() async throws {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    model.session.setLibraryForLayoutTest(phase: .running, apps: [])
    model.refresh(reportsFailure: false) { _ in
      Issue.record("The interrupted refresh should be cancelled before reading Android")
    }
    let interrupted = try #require(model.refreshTask)
    model.session.onPause?(true)
    #expect(interrupted.isCancelled)
    #expect(model.refreshTask == nil)
    #expect(model.refreshState == .idle)
    #expect(model.appManagement.refreshOnResume)

    model.session.onPause?(false)
    let retry = try #require(model.refreshTask)
    #expect(!retry.isCancelled)
    #expect(!model.appManagement.refreshOnResume)
    // No real Android session is attached to this test.
    model.session.onStop?()
    await interrupted.value
    await retry.value
    #expect(model.refreshTask == nil)
  }

  @Test(arguments: [("K", "\u{212A}"), ("Caf\u{E9}", "Cafe\u{301}")])
  func aDockLauncherRequiresItsExactActivity(original: String, other: String) {
    let saved = GuestApp(package: "test.app", activity: "." + original, label: "Old")
    let launcher = LauncherApp(saved, owner: .attached)
    let replacement = GuestApp(package: "test.app", activity: other, label: "Old")
    #expect(launcher.component.listed(in: [replacement]) == nil)
    let renamed = GuestApp(package: "test.app", activity: "test.app." + original, label: "New")
    #expect(saved.id.listed(in: [replacement, renamed])?.label == "New")
  }

  @Test func anInterruptedLauncherRemovalAlsoRetriesThePackageLookup() async throws {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    let session = UUID()
    model.refresh(reportsFailure: false) { _ in
      Issue.record("The interrupted lookup should be cancelled")
    }
    let lookup = try #require(model.refreshTask)
    let removal = Task<Void, Never> {}
    model.syncTask = removal
    model.pendingLauncherRemoval = ["test.notes"]
    model.pauseRefresh(sessionID: session)
    #expect(lookup.isCancelled)
    #expect(removal.isCancelled)
    #expect(!model.appManagement.refreshOnResume)
    #expect(model.pendingLauncherRemoval == nil)
    let check = try #require(model.launcherRecheck)
    let now = SuspendingClock.now
    var confirmed: LauncherLedger.IDs?
    let timer = check.resume(
      runningSession: { session }, now: now,
      sleep: { deadline in #expect(deadline == now) },
      confirm: { confirmed = $0 })
    await timer?.value
    await lookup.value
    #expect(confirmed == ["test.notes"])
  }

  @Test func failedListingKeepsAppsAndSkipsLauncherCleanup() async {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    let app = GuestApp(package: "test.app", activity: "Main", label: "Notes")
    model.session.setLibraryForLayoutTest(phase: .running, apps: [app])
    for failure in [GuestError.replyTooLarge, .invalidReply] {
      let missing = LauncherLedger.ID(app.id)
      model.refresh(reportsFailure: true, confirming: [missing]) { _ in throw failure }
      await model.refreshTask?.value
      #expect(model.refreshState == .failed)
      #expect(model.session.library == [app])
      #expect(model.syncTask == nil)
      #expect(model.error != nil)
    }
  }

  @Test(arguments: [false, true])
  func aLateUninstallLeavesTheNewInstallationAlone(sameVersion: Bool) {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    let first = GuestApp(package: "test.app", activity: "Main", label: "Notes", versionCode: 1)
    let next = GuestApp(package: "test.app", activity: "Main", label: "Notes", versionCode: 2)
    let other = GuestApp(package: "test.other", activity: "Main", label: "Map")
    model.session.setLibraryForLayoutTest(phase: .running, apps: [first])
    let before = model.listedPackage(first.package)
    if sameVersion { model.settled.installed(first.package) }
    let updated = [other, sameVersion ? first : next]
    model.session.setLibraryForLayoutTest(phase: .running, apps: updated)
    model.applyRemoval(before)
    #expect(model.session.library == updated)

    let current = model.listedPackage(first.package)
    model.session.setLibraryForLayoutTest(phase: .running, apps: Array(updated.reversed()))
    model.applyRemoval(current)
    #expect(model.session.library == [other])
  }

  @Test func longRecoveryPathsFitWhenAndroidHasStopped() async throws {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    model.page = .sharing
    let folder = model.sharedFolder
    for index in 1...3 {
      let url = URL(
        filePath: "/Temporary/Replacement \(index)/\(String(repeating: "a", count: 220))")
      let location = FolderRecoveryLocation(url, identity: FolderAccess.Identity(stat()))
      folder.remember(
        location, for: URL(filePath: "/Shared/Folder \(index)/\(url.lastPathComponent)"))
      await folder.reveal(location) { _ in Issue.record("Revealed a missing file") }
    }
    try check(model, "Stopped with temporary save locations")
  }

  @Test func libraryMinimumSize() throws {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    let reopened = GetApps.shared.reopened
    defer { GetApps.shared.reopened = reopened }

    for phase in [RuntimeManager.Phase.stopped, .waitingForAndroid, .running] {
      for guide in [false, true] {
        for count in [0, 1, 11, 200] {
          // An empty running library always shows the guide.
          if phase == .running && count == 0 && !guide { continue }
          GetApps.shared.reopened = guide && phase != .running
          let apps = (0..<count).map {
            GuestApp(package: "test.app\($0)", activity: "Main", label: "App \($0)", system: guide)
          }
          model.session.setLibraryForLayoutTest(phase: phase, apps: apps)
          model.page = .apps
          try check(model, "\(phase) guide=\(guide) apps=\(count)")
        }
      }
      for page in LibraryPage.allCases where page != .apps {
        model.page = page
        try check(model, "\(phase) \(page)")
      }
    }
  }

  private func check(_ model: LibraryModel, _ state: String) throws {
    let root = LibraryView(model: model, session: model.session)
    let host = NSHostingController(rootView: root)
    let window = NSWindow(contentViewController: host)
    window.setContentSize(NSSize(width: 930, height: 620))
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    window.toolbarStyle = .unified
    window.isReleasedWhenClosed = false
    defer { window.close() }
    host.view.layoutSubtreeIfNeeded()
    // The hosting controller includes the unified toolbar in its fitting size.
    let fitting = host.sizeThatFits(in: .zero)
    var minimum = fitting
    minimum.height -= host.view.safeAreaInsets.top
    #expect(minimum == NSSize(width: 720, height: 470), "\(state)")
    let split = try #require(splitView(in: host.view))
    #expect(split.frame.height <= 620, "\(state)")

    window.setContentSize(fitting)
    host.view.layoutSubtreeIfNeeded()
    #expect(split.frame.height <= fitting.height, "\(state) at minimum size")
  }

  private func splitView(in view: NSView) -> NSSplitView? {
    if let split = view as? NSSplitView { return split }
    for child in view.subviews {
      if let split = splitView(in: child) { return split }
    }
    return nil
  }
}
