#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import PlayerInput
import Testing

@Suite("Virtual window scrolling")
struct VirtualScrollTests {
  private var scroll = VirtualScroll()
  private let content = CGRect(x: 50, y: -25, width: 200, height: 400)
  private let center = CGPoint(x: 150, y: 175)

  private mutating func send(
    _ phase: VirtualScroll.Phase, dx: CGFloat = 0, dy: CGFloat = 0,
    at point: CGPoint? = nil, precise: Bool = true
  ) -> [VirtualScroll.Touch] {
    scroll.handle(phase, at: point ?? center, in: content, dx: dx, dy: dy, precise: precise)
  }

  @Test mutating func dragKeepsItsAnchorAndFractionalTravel() {
    #expect(send(.began, dx: 0.25, dy: -2.5) == [])
    #expect(
      send(.changed, dy: -3.5, at: .zero) == [
        .down(center), .move(CGPoint(x: 150.25, y: 181)),
      ])
    #expect(scroll.isDragging)
    #expect(send(.changed, dx: -0.5, dy: 0.125) == [.move(CGPoint(x: 149.75, y: 180.875))])
    let last = CGPoint(x: 149.75, y: 180.5)
    #expect(send(.ended, dy: 0.375) == [.move(last), .up(last)])
    #expect(!scroll.isDragging)
    #expect(send(.momentum, dy: 15) == [])
    #expect(send(.ended, dy: 15) == [])
  }

  @Test mutating func liveResizeKeepsTheFingerOnTheSameGuestPixels() {
    let start = CGPoint(x: 64.5, y: 175)
    let larger = CGRect(x: 0, y: 0, width: 400, height: 800)
    #expect(send(.began, dy: -10, at: start) == [.down(start), .move(CGPoint(x: 64.5, y: 185))])
    #expect(
      scroll.handle(.changed, at: .zero, in: larger, dx: 0, dy: -8, precise: true)
        == [.move(CGPoint(x: 29, y: 428))])
    #expect(send(.cancelled) == [.cancel(CGPoint(x: 64.5, y: 189))])
  }

  @Test(arguments: [false, true])
  mutating func liftingAfterAFractionalResizeKeepsTheLastPixel(repeated: Bool) throws {
    // On a 400 by 800 panel the last move lands on pixel (26, 510).
    let start = CGPoint(x: 63, y: 110)
    let moved = CGPoint(x: 63, y: 120)
    #expect(send(.began, dy: -10, at: start) == [.down(start), .move(moved)])
    if repeated {
      let step = CGRect(x: 0, y: 0, width: 203, height: 406)
      #expect(scroll.handle(.changed, at: .zero, in: step, dx: 0, dy: 0, precise: true) == [])
    }
    let larger = CGRect(x: 10, y: 0, width: 201, height: 402)
    let end = scroll.handle(.ended, at: .zero, in: larger, dx: 0, dy: 0, precise: true)
    guard case .up(let point) = try #require(end.first) else {
      Issue.record("Expected the finger to lift")
      return
    }
    #expect(Int((point.x - larger.minX) * 400 / larger.width) == 26)
    #expect(Int((larger.maxY - point.y) * 800 / larger.height) == 510)
  }

  @Test mutating func movingThePictureDoesNotStartADrag() {
    let shifted = content.offsetBy(dx: 300, dy: 0)
    #expect(send(.began, dy: -2) == [])
    #expect(scroll.handle(.changed, at: .zero, in: shifted, dx: 0, dy: -1, precise: true) == [])
    #expect(
      scroll.handle(.ended, at: .zero, in: shifted, dx: 0, dy: -3, precise: true) == [
        .down(CGPoint(x: 450, y: 175)), .move(CGPoint(x: 450, y: 181)),
        .up(CGPoint(x: 450, y: 181)),
      ])
  }

  @Test mutating func noTapWithoutADrag() {
    #expect(send(.began) == [])
    #expect(send(.changed) == [])
    #expect(send(.ended) == [])
    #expect(send(.began, dx: 0.5) == [])
    #expect(send(.ended, dx: -0.5) == [])
    #expect(send(.discrete) == [])
    #expect(send(.momentum, dy: -40) == [])
  }

  @Test mutating func changedCanStartAndCancellationNeverFlings() {
    let last = CGPoint(x: 150, y: 165)
    #expect(send(.changed, dy: 10) == [.down(center), .move(last)])
    #expect(send(.cancelled, dy: 10) == [.cancel(last)])
    #expect(send(.ended) == [])
    #expect(send(.changed, dy: 10) == [.down(center), .move(last)])
    #expect(send(.momentum, dy: 10) == [.up(last)])
    #expect(send(.momentum, dy: 10) == [])
  }

  @Test mutating func ignoresAnEntireGestureThatStartedInABar() {
    #expect(send(.began, at: CGPoint(x: content.minX.nextDown, y: 100)) == [])
    #expect(send(.changed, dy: 10) == [])
    #expect(send(.ended, dy: 10) == [])
    #expect(send(.discrete, dy: 10, at: .zero) == [])
    #expect(send(.changed, dx: 10) == [.down(center), .move(CGPoint(x: 160, y: 175))])
  }

  @Test mutating func clampsToInclusiveEdgesAndReversesImmediately() {
    let corner = CGPoint(x: content.maxX, y: content.maxY)
    #expect(send(.began, dx: 50, dy: -50, at: corner) == [])
    let opposite = content.origin
    #expect(send(.changed, dx: -300, dy: 500) == [.down(corner), .move(opposite)])
    #expect(send(.changed, dx: -1, dy: 1) == [])
    let last = CGPoint(x: 50.25, y: -24.5)
    #expect(send(.changed, dx: 0.25, dy: -0.5) == [.move(last)])
    #expect(send(.ended) == [.up(last)])
  }

  @Test mutating func wheelEventsFinishIndependently() {
    let down = CGPoint(x: 150, y: 129)
    let right = CGPoint(x: 156.5, y: 175)
    #expect(send(.discrete, dy: 1, precise: false) == [.down(center), .move(down), .up(down)])
    #expect(send(.discrete, dx: 0.5) == [.down(center), .move(right), .up(right)])
    #expect(!scroll.isDragging)
  }

  @Test mutating func missingPictureCannotStartOrContinueADrag() {
    #expect(scroll.handle(.began, at: .zero, in: .zero, dx: 10, dy: 0, precise: true) == [])
    #expect(send(.changed, dx: 10) == [])
    let last = CGPoint(x: 160, y: 175)
    #expect(send(.began, dx: 10) == [.down(center), .move(last)])
    #expect(
      scroll.handle(.changed, at: center, in: .null, dx: 0, dy: 10, precise: true)
        == [.cancel(last)])
    #expect(send(.ended) == [])
  }

  @Test mutating func newGestureCancelsAnUnfinishedDragAndResetForgetsIt() {
    let last = CGPoint(x: 150, y: 185)
    #expect(send(.began, dy: -10) == [.down(center), .move(last)])
    #expect(send(.began) == [.cancel(last)])
    #expect(send(.changed, dy: -10) == [.down(center), .move(last)])
    scroll.reset()
    #expect(!scroll.isDragging)
    #expect(send(.ended) == [])
    #expect(send(.changed, dx: 2) == [])
    scroll.reset()
    #expect(send(.changed, dy: -10) == [.down(center), .move(last)])
  }
}
