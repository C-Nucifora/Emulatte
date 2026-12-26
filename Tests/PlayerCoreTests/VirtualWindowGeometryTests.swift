#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import PlayerCore
import Testing

@Suite("Virtual window touch pixels")
struct VirtualWindowGeometryTests {
  private let portrait = VirtualWindowGeometry(width: 800, height: 1600, density: 320)
  private let content = CGRect(x: 50, y: -25, width: 400, height: 800)

  @Test func retinaCornersAndPixelBoundaries() throws {
    for (point, x, y) in [
      (CGPoint(x: 50, y: 775), 0, 0),
      (CGPoint(x: 450, y: 775), 799, 0),
      (CGPoint(x: 50, y: -25), 0, 1599),
      (CGPoint(x: 450, y: -25), 799, 1599),
      (CGPoint(x: 250, y: 375), 400, 800),
      (CGPoint(x: 64.5, y: 746), 29, 58),
      (CGPoint(x: 64.5.nextDown, y: 746.nextUp), 28, 57),
    ] {
      let pixel = try #require(portrait.touchPixel(at: point, in: content, for: .down))
      #expect(pixel.x == x && pixel.y == y)
    }
  }

  @Test func rotationAndResizeUseTheCurrentBufferAndDrawnRect() throws {
    let point = CGPoint(x: 150, y: 175)
    let before = try #require(portrait.touchPixel(at: point, in: content, for: .down))
    #expect(before.x == 200 && before.y == 1200)

    let landscape = VirtualWindowGeometry(width: 1280, height: 720, density: 240)
    let resized = CGRect(x: -10, y: 85, width: 640, height: 360)
    let after = try #require(landscape.touchPixel(at: point, in: resized, for: .down))
    #expect(after.x == 320 && after.y == 540)
  }

  @Test func onlyHeldContactsReachAcrossTheBorders() throws {
    for (point, x, y) in [
      (CGPoint(x: content.minX.nextDown, y: 575), 0, 400),
      (CGPoint(x: content.maxX.nextUp, y: 575), 799, 400),
      (CGPoint(x: 150, y: content.maxY.nextUp), 200, 0),
      (CGPoint(x: 150, y: content.minY.nextDown), 200, 1599),
      (CGPoint(x: -CGFloat.greatestFiniteMagnitude, y: CGFloat.greatestFiniteMagnitude), 0, 0),
      (CGPoint(x: 900, y: -500), 799, 1599),
    ] {
      #expect(portrait.touchPixel(at: point, in: content, for: .down) == nil)
      for action in [VirtualTouchAction.move, .up, .cancel] {
        let pixel = try #require(portrait.touchPixel(at: point, in: content, for: action))
        #expect(pixel.x == x && pixel.y == y)
      }
    }
  }

  @Test func everyPixelCenterRoundTripsAtFractionalScales() throws {
    let rect = CGRect(x: -17.25, y: 4.75, width: 31.5, height: 15.25)
    for (width, height) in [(1, 1), (1, 17), (23, 1), (37, 59), (59, 37)] {
      let geometry = VirtualWindowGeometry(width: width, height: height, density: 160)
      for y in 0..<height {
        for x in 0..<width {
          let point = CGPoint(
            x: rect.minX + (CGFloat(x) + 0.5) * rect.width / CGFloat(width),
            y: rect.maxY - (CGFloat(y) + 0.5) * rect.height / CGFloat(height))
          let pixel = try #require(geometry.touchPixel(at: point, in: rect, for: .down))
          #expect(pixel.x == x && pixel.y == y)
        }
      }
    }
  }

  @Test func geometryMustFitTheGuestProtocol() throws {
    let limit = Int(Int32.max)
    let corner = CGPoint(x: content.maxX, y: content.minY)
    let wide = VirtualWindowGeometry(width: limit, height: 1, density: limit)
    let pixel = try #require(wide.touchPixel(at: corner, in: content, for: .down))
    #expect(pixel.x == limit - 1 && pixel.y == 0)
    for (width, height, density) in [
      (0, 1, 1), (1, -1, 1), (1, 1, 0), (limit + 1, 1, 1), (1, limit + 1, 1),
      (1, 1, limit + 1), (limit, limit, 1),
    ] {
      let geometry = VirtualWindowGeometry(width: width, height: height, density: density)
      #expect(geometry.touchPixel(at: corner, in: content, for: .move) == nil)
    }
  }

  @Test func extremeFiniteRectanglesKeepTheirCenterAndEdges() throws {
    let huge = CGFloat.greatestFiniteMagnitude
    let rect = CGRect(x: 0, y: 0, width: huge, height: huge)
    let center = CGPoint(x: huge / 2, y: huge / 2)
    let pixel = try #require(portrait.touchPixel(at: center, in: rect, for: .down))
    #expect(pixel.x == 400 && pixel.y == 800)

    // Adding the width to this origin rounds the right edge down.
    let origin = CGFloat(1 << 53)
    let rounded = CGRect(x: origin, y: origin, width: 2.5, height: 2.5)
    let corner = CGPoint(x: rounded.maxX, y: rounded.minY)
    let last = try #require(portrait.touchPixel(at: corner, in: rounded, for: .down))
    #expect(last.x == 799 && last.y == 1599)
  }

  @Test func invalidPointsAndRectanglesNeverProduceAContact() {
    for bad in [CGFloat.nan, .infinity, -.infinity] {
      for point in [CGPoint(x: bad, y: 0), CGPoint(x: 100, y: bad)] {
        #expect(portrait.touchPixel(at: point, in: content, for: .up) == nil)
      }
    }
    let huge = CGFloat.greatestFiniteMagnitude
    for rect in [
      CGRect.zero, .null, .infinite,
      CGRect(x: 0, y: 0, width: -1, height: 2),
      CGRect(x: 0, y: 0, width: 2, height: 0),
      CGRect(x: CGFloat.nan, y: 0, width: 2, height: 1),
      CGRect(x: 0, y: 0, width: 2, height: CGFloat.infinity),
      CGRect(x: huge, y: 0, width: huge, height: 1),
      CGRect(x: 0, y: huge, width: 1, height: 1),
    ] {
      #expect(portrait.touchPixel(at: .zero, in: rect, for: .move) == nil)
    }
  }
}
