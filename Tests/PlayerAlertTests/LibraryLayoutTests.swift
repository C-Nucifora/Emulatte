import AppKit
import PlayerCore
import SwiftUI
import Testing

@testable import Emulatte

@MainActor
struct LibraryLayoutTests {
  @Test func failedListingKeepsAppsAndSkipsLauncherCleanup() async {
    _ = NSApplication.shared
    let model = LibraryModel(lock: nil)
    let app = GuestApp(package: "test.app", activity: "Main", label: "Notes")
    model.session.setLibraryForLayoutTest(phase: .running, apps: [app])
    for failure in [GuestError.replyTooLarge, .invalidReply] {
      model.refresh(reportsFailure: true, confirming: [app.id]) { _ in throw failure }
      await model.refreshTask?.value
      #expect(model.refreshState == .failed)
      #expect(model.session.library == [app])
      #expect(model.syncTask == nil)
      #expect(model.error != nil)
    }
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
