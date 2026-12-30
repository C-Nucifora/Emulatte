#if os(macOS) || os(Linux)
  #if canImport(CoreGraphics)
    import CoreGraphics
  #endif
  import Foundation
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
      try touch(point, in: TouchMapping(source: layout.source, bounds: layout.bounds))
    }

    private func touch(_ point: CGPoint, in mapping: TouchMapping) throws -> String {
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

    @Test func fractionalFitsKeepTheCenterAndTheFlushEdge() throws {
      for (source, size, edge) in [
        (CGSize(width: 824, height: 1468), CGSize(width: 480, height: 1024), CGPoint(x: 0, y: 512)),
        (CGSize(width: 1170, height: 2532), CGSize(width: 600, height: 480), CGPoint(x: 300, y: 0)),
        (CGSize(width: 1468, height: 824), CGSize(width: 900, height: 800), CGPoint(x: 0, y: 400)),
        (CGSize(width: 734, height: 412), CGSize(width: 900, height: 800), CGPoint(x: 0, y: 400)),
      ] {
        let bounds = CGRect(origin: .zero, size: size)
        let mapping = TouchMapping(source: source, bounds: bounds)
        #expect(mapping.video.contains(edge))
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let line = try touch(center, in: mapping)
        #expect(line == "touch 3 1:16384:16384")
      }
    }

    @Test func aFractionalOriginKeepsTheFirstPixelInThePicture() throws {
      let bounds = CGRect(x: 0.3, y: 0.4, width: 480, height: 480)
      let mapping = TouchMapping(source: CGSize(width: 960, height: 960), bounds: bounds)
      #expect(mapping.video.contains(bounds.origin))
      #expect(try touch(bounds.origin, in: mapping) == "touch 3 1:0:32767")
    }

    @Test func clickTracksTheVisibleFrameThroughRotationAndScaleChanges() throws {
      let bounds = CGRect(x: 0, y: 0, width: 700, height: 420)
      let point = CGPoint(x: 450, y: 150)
      // The old portrait frame has side bars. On the new frame both axes land
      // at 9/14, exactly halfway between two engine coordinates.
      for (source, expected) in [
        (CGSize(width: 840, height: 1400), "29386:21065"),
        (CGSize(width: 1400, height: 840), "21065:21065"),
        (CGSize(width: 700, height: 420), "21065:21065"),
      ] {
        let mapping = TouchMapping(source: source, bounds: bounds)
        let line = try touch(point, in: mapping)
        #expect(line == "touch 3 1:\(expected)")
      }
    }

    @Test func fractionalLetterboxingPreservesHalfStepsOnBothAxes() throws {
      // The long side fits into 2576/3 points. A click 368 points before its
      // center lands at 1/14 of the picture, or exactly 2340.5 engine units.
      let wide = TouchMapping(
        source: CGSize(width: 1120, height: 840),
        bounds: CGRect(x: 0, y: 0, width: 1200, height: 644))
      let tall = TouchMapping(
        source: CGSize(width: 840, height: 1120),
        bounds: CGRect(x: 0, y: 0, width: 644, height: 1200))
      #expect(try touch(CGPoint(x: 232, y: 322), in: wide) == "touch 3 1:2341:16384")
      #expect(try touch(CGPoint(x: 322, y: 968), in: tall) == "touch 3 1:16384:2341")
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
