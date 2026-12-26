import AppKit
import PlayerCore
import SwiftUI
import Testing

@testable import Emulatte

@MainActor
struct LibraryLayoutTests {
  @Test func libraryMinimumSize() {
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
          check(model, "\(phase) guide=\(guide) apps=\(count)")
        }
      }
      for page in LibraryPage.allCases where page != .apps {
        model.page = page
        check(model, "\(phase) \(page)")
      }
    }
  }

  private func check(_ model: LibraryModel, _ state: String) {
    let root = LibraryView(model: model, session: model.session)
    let host = NSHostingController(rootView: root)
    let window = NSWindow(contentViewController: host)
    window.setContentSize(NSSize(width: 930, height: 620))
    window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
    window.toolbarStyle = .unified
    window.isReleasedWhenClosed = false
    defer { window.close() }
    host.view.layoutSubtreeIfNeeded()
    let minimum = host.sizeThatFits(in: .zero)
    #expect(minimum == NSSize(width: 720, height: 470), "\(state)")
    if let split = splitView(in: host.view) {
      #expect(split.frame.height <= 620, "\(state)")
    }
  }

  private func splitView(in view: NSView) -> NSSplitView? {
    if let split = view as? NSSplitView { return split }
    for child in view.subviews {
      if let split = splitView(in: child) { return split }
    }
    return nil
  }
}
