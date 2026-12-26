import AppKit
import Testing

@testable import Emulatte

@MainActor
struct RecordingIndicatorTests {
  @Test func onlyStopInterceptsClicksOverThePicture() throws {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 399, height: 459),
      styleMask: [.titled], backing: .buffered, defer: false)
    let content = try #require(window.contentView)
    let picture = NSView(frame: content.bounds)
    content.addSubview(picture)
    let badge = RecordingIndicator {}
    badge.install(in: content)
    let row = try #require(badge.subviews.compactMap { $0 as? NSStackView }.first)
    let labels = row.arrangedSubviews.compactMap { $0 as? NSTextField }
    let stop = try #require(row.arrangedSubviews.compactMap { $0 as? NSButton }.first)
    #expect(labels.count == 2)
    for ready in [false, true] {
      badge.setReady(ready)
      content.layoutSubtreeIfNeeded()
      #expect(labels.last?.stringValue == (ready ? "Recording" : "Waiting for Android…"))
      for view in row.arrangedSubviews {
        let center = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        let point = view.convert(center, to: content.superview)
        let hit = content.hitTest(point)
        #expect(hit === (view === stop ? stop : picture))
      }
    }
  }
}
