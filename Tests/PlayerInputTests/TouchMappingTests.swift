#if os(macOS)
  import CoreGraphics
  import Testing

  @testable import EngineClient
  @testable import PlayerInput

  @Suite("Pointer to touch mapping")
  struct TouchMappingTests {
    private struct Layout {
      let name: String
      let source: CGSize
      let bounds: CGRect
      let video: CGRect
    }

    private let layouts = [
      Layout(
        name: "settled at 2x", source: CGSize(width: 824, height: 1468),
        bounds: CGRect(x: 0, y: 0, width: 412, height: 734),
        video: CGRect(x: 0, y: 0, width: 412, height: 734)),
      Layout(
        name: "same window after moving to a 1x screen", source: CGSize(width: 412, height: 734),
        bounds: CGRect(x: 0, y: 0, width: 412, height: 734),
        video: CGRect(x: 0, y: 0, width: 412, height: 734)),
      Layout(
        name: "bars at the sides during a drag", source: CGSize(width: 400, height: 800),
        bounds: CGRect(x: 0, y: 0, width: 1000, height: 400),
        video: CGRect(x: 400, y: 0, width: 200, height: 400)),
      Layout(
        name: "bars above and below", source: CGSize(width: 1600, height: 800),
        bounds: CGRect(x: 0, y: 0, width: 400, height: 800),
        video: CGRect(x: 0, y: 300, width: 400, height: 200)),
    ]

    /// The line that the engine reads, so rounding and clamping count too.
    private func touch(_ point: CGPoint, in layout: Layout) throws -> String {
      let mapping = TouchMapping(source: layout.source, bounds: layout.bounds)
      let contact = try #require(mapping.contact(id: 1, at: point))
      return try EngineCommand.touch(display: 3, contacts: [contact]).encoded()
    }

    @Test func cornersAndCenterReachTheMatchingGuestPixels() throws {
      for layout in layouts {
        let video = TouchMapping(source: layout.source, bounds: layout.bounds).video
        #expect(video == layout.video, "\(layout.name)")
        let points = [
          (CGPoint(x: video.minX, y: video.maxY), "0:0"),
          (CGPoint(x: video.maxX, y: video.maxY), "32767:0"),
          (CGPoint(x: video.minX, y: video.minY), "0:32767"),
          (CGPoint(x: video.maxX, y: video.minY), "32767:32767"),
          (CGPoint(x: video.midX, y: video.midY), "16384:16384"),
        ]
        for (point, expected) in points {
          #expect(try touch(point, in: layout) == "touch 3 1:\(expected)", "\(layout.name)")
        }
      }
    }

    @Test func draggingIntoTheBarsStaysOnTheNearestEdge() throws {
      let sides = layouts[2]
      #expect(try touch(CGPoint(x: 100, y: 200), in: sides) == "touch 3 1:0:16384")
      #expect(try touch(CGPoint(x: 990, y: 500), in: sides) == "touch 3 1:32767:0")
      let above = layouts[3]
      #expect(try touch(CGPoint(x: 200, y: 700), in: above) == "touch 3 1:16384:0")
      #expect(try touch(CGPoint(x: -20, y: 10), in: above) == "touch 3 1:0:32767")
    }

    @Test func noPictureMeansNoTouch() {
      let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
      let waiting = TouchMapping(source: .zero, bounds: bounds)
      #expect(waiting.video.isEmpty)
      #expect(waiting.contact(id: 1, at: CGPoint(x: 10, y: 10)) == nil)
      let hidden = TouchMapping(source: CGSize(width: 400, height: 800), bounds: .zero)
      #expect(hidden.contact(id: 1, at: .zero) == nil)
    }
  }
#endif
