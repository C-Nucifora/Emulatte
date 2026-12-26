import AppKit
import GameControls
import Testing

@testable import Emulatte

@MainActor
struct ControlsEventsTests {
  private final class Sink: ControlsSink {
    var touches = 0
    var lifts = 0
    func touchDown(contact id: Int, x: Double, y: Double) { touches += 1 }
    func touchMove(contact id: Int, x: Double, y: Double) {}
    func touchUp(contact id: Int, x: Double, y: Double) { lifts += 1 }
    func touchesDidChange() {}
  }

  enum Interruption: CaseIterable { case focus, sheet, menu, hide, sleep, close }

  @Test(arguments: Interruption.allCases)
  func monitorCancelsRepeats(_ interruption: Interruption) throws {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
      styleMask: [.titled], backing: .buffered, defer: false)
    let view = try #require(window.contentView)
    let sink = Sink()
    let body = MacroControl(
      bindings: [.key(15)], steps: [.tap(at: ControlPoint(x: 0.5, y: 0.5), duration: 1)],
      repeatCount: 3)
    let control = Control(id: "a", label: "Tap", kind: .macro(body))
    let session = try ControlsSession(
      profile: ControlProfile(name: "Game", controls: [control]), width: 400, height: 400,
      sink: sink)
    // Keep synthetic sleep and hide notifications local to this monitor.
    let center = NotificationCenter()
    let workspace = NotificationCenter()
    let events = ControlsEvents(
      session: session, view: view, center: center, workspaceCenter: workspace)
    events.start()
    defer { events.stop() }
    #expect(session.handle(ControlsKeyEvent(code: 15, isDown: true, time: 0)))
    #expect(session.repeatingMacros.first?.repeatsLeft == 2)
    center.post(name: NSWindow.didResignKeyNotification, object: nil)
    #expect(sink.lifts == 0)
    switch interruption {
    case .focus: center.post(name: NSWindow.didResignKeyNotification, object: window)
    case .sheet: center.post(name: NSWindow.willBeginSheetNotification, object: window)
    case .menu: center.post(name: NSMenu.didBeginTrackingNotification, object: NSMenu(title: "Game"))
    case .hide: center.post(name: NSApplication.willHideNotification, object: NSApp)
    case .sleep: workspace.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
    case .close: center.post(name: NSWindow.willCloseNotification, object: window)
    }
    #expect(sink.lifts == 1)
    #expect(!session.needsTicks)
    #expect(session.repeatingMacros.isEmpty)
    session.tick(at: 10)
    #expect(sink.touches == 1)
  }
}
