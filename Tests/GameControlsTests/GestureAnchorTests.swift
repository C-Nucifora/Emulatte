import Testing

@testable import GameControls

/// Contact sequences checked against fd18a5dd on a 450 by 1000 display.
/// Preserve the target under the first touch, even for strokes that go offscreen.
struct GestureAnchorTests {
  private func engine(_ kind: ControlKind) throws -> ControlEngine {
    var engine = ControlEngine()
    _ = engine.setDisplaySize(width: 450, height: 1000)
    _ = try engine.load(
      ControlProfile(name: "Game", controls: [Control(id: "a", label: "A", kind: kind)]))
    return engine
  }

  private func swipe(
    _ start: ControlPoint, _ angle: Double, _ distance: Double, sample: Double = 0.075
  ) throws -> [Event] {
    var engine = try engine(
      .swipe(SwipeControl(from: start, angle: angle, distance: distance, bindings: [.key(Keys.e)])))
    var updates = engine.handle(.keyDown(Keys.e), at: 0).updates
    updates += engine.handle(.tick, at: sample).updates
    updates += engine.handle(.tick, at: 0.15).updates
    return updates.events
  }

  @Test func dragsAndFlicksStartOnTheChosenTarget() throws {
    #expect(
      try swipe(point(0.9, 0.5), 0, 0.2) == [
        .down(405, 500), .move(450, 500), .up(450, 500),
      ])
    #expect(
      try swipe(point(0.3, 0.5), 180, 0.3) == [
        .down(135, 500), .move(0, 500), .up(0, 500),
      ])
    #expect(
      try swipe(point(0.5, 0.1), 270, 0.3, sample: 0.0375) == [
        .down(225, 100), .move(225, 25), .move(225, 0), .up(225, 0),
      ])
  }

  @Test func inwardSwipesStillStartOnAllFourEdges() throws {
    #expect(
      try swipe(point(0, 0.5), 0, 0.2) == [
        .down(0, 500), .move(100, 500), .move(200, 500), .up(200, 500),
      ])
    #expect(
      try swipe(point(1, 0.5), 180, 0.2) == [
        .down(450, 500), .move(350, 500), .move(250, 500), .up(250, 500),
      ])
    #expect(
      try swipe(point(0.5, 0), 90, 0.2) == [
        .down(225, 0), .move(225, 100), .move(225, 200), .up(225, 200),
      ])
    #expect(
      try swipe(point(0.5, 1), 270, 0.2) == [
        .down(225, 1000), .move(225, 900), .move(225, 800), .up(225, 800),
      ])
  }

  @Test func outwardSwipeStaysPutAndDiagonalSlidesAlongTheEdge() throws {
    #expect(try swipe(point(1, 0.5), 0, 0.2) == [.down(450, 500), .up(450, 500)])
    #expect(
      try swipe(point(0.9, 0.3), 45, 0.2) == [
        .down(405, 300), .move(450, 370.71), .move(450, 441.42), .up(450, 441.42),
      ])
  }

  @Test func pinchAndRotationKeepTheChosenCenter() throws {
    var near = try engine(
      .pinchRotate(PinchRotateControl(center: point(0.9, 0.3), radius: 0.2, zoomOut: [.key(27)])))
    let down = near.handle(.keyDown(27), at: 0).updates
    #expect(down.events == [.down(450, 300), .down(360, 300)])
    let turn = near.handle(.rotate(degrees: -90, phase: .began), at: 0).updates
    #expect(Array(turn.suffix(2)).events == [.move(405, 345), .move(405, 255)])

    var corner = try engine(.pinchRotate(PinchRotateControl(center: point(1, 0), radius: 0.2)))
    let pinch = corner.handle(.magnify(-0.2, phase: .began), at: 0).updates
    #expect(pinch.events == [.down(450, 0), .down(449, 0), .move(449.2, 0)])
  }
}
