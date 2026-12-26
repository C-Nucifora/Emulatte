import AppKit
import SwiftUI
import Testing

@testable import Emulatte

@MainActor
struct RuntimeFooterTests {
  // Measure the frames SwiftUI gives the text without taking a screenshot.
  private struct Marker: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
  }

  @Test(arguments: [CGFloat(340), 640, 960])
  func paragraphsShareTheLeadingEdgeAndDoNotOverlap(width: CGFloat) throws {
    _ = NSApplication.shared
    let first = NSView()
    let second = NSView()
    let host = NSHostingView(rootView: RuntimeFooter {
      Text(String(repeating: "Setup instructions. ", count: 10)).background(Marker(view: first))
      Text("A second paragraph.").background(Marker(view: second))
    }.frame(width: width))
    host.setFrameSize(host.fittingSize)
    host.layoutSubtreeIfNeeded()
    try #require(first.isDescendant(of: host) && second.isDescendant(of: host))
    let a = first.convert(first.bounds, to: host)
    let b = second.convert(second.bounds, to: host)
    #expect(!a.isEmpty && !b.isEmpty)
    #expect(a.minX == host.bounds.minX && b.minX == a.minX)
    #expect(host.isFlipped ? a.maxY <= b.minY : b.maxY <= a.minY)
    #expect(host.bounds.contains(a.union(b)))
  }
}
