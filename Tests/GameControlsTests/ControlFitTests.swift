import Foundation
import Testing

@testable import GameControls

#if canImport(CoreGraphics)
  import CoreGraphics
#endif

struct ControlFitTests {
  private let portrait = ControlPlacement(size: CGSize(width: 400, height: 800))

  private func swipe(_ from: ControlPoint, angle: Double, distance: Double) -> Control {
    Control(
      id: "swipe", label: "Swipe",
      kind: .swipe(
        SwipeControl(from: from, angle: angle, distance: distance, bindings: [.key(Keys.e)])))
  }

  @Test func stickTouchesAndPickingFollowTheVisibleCenter() throws {
    let stick = joystick(travelTime: 0)
    let profile = ControlProfile(name: "Game", controls: [stick])
    let fit = ControlFit(stick, aspect: portrait.aspect)
    #expect(fit.adjustment == .moved)
    let positions = fit.handles.map { portrait.position($0.1) }
    #expect(positions == [CGPoint(x: 160, y: 400), CGPoint(x: 320, y: 400)])
    let body = PlacementTarget(stick.id, .body)
    let sizes = [body: CGSize(width: 22, height: 22)]
    #expect(portrait.hitTest(positions[0], in: profile, sizes: sizes) == body)
    #expect(portrait.hitTest(CGPoint(x: 80, y: 400), in: profile, sizes: sizes) == nil)

    var engine = ControlEngine()
    _ = try engine.load(profile)
    _ = engine.setDisplaySize(width: 400, height: 800)
    let updates = engine.handle(.controller(ControllerState(leftX: 1)), at: 0).updates
    #expect(updates.map { CGPoint(x: $0.x, y: $0.y) } == positions)
  }

  @Test func firstEditStartsAtTheVisibleHandleAndOnlyAnEditChangesTheDraft() throws {
    let stick = joystick()
    let profile = ControlProfile(name: "Game", controls: [stick])
    var history = ProfileHistory(profile)
    for dx in [0.0, -1, -80] {
      let blocked = portrait.moving(stick, .body, by: CGSize(width: dx, height: 0))
      history.change(to: ControlProfile(name: "Game", controls: [blocked]))
    }
    #expect(!history.canUndo)
    let moved = portrait.moving(stick, .body, by: CGSize(width: 1, height: 0))
    guard case .joystick(let body) = moved.kind else {
      Issue.record("Lost joystick")
      return
    }
    #expect(abs(body.center.x * 400 - 161) < 1e-9)
    #expect(body.radius == 0.2)
    history.change(to: ControlProfile(name: "Game", controls: [moved]))
    history.undo()
    #expect(try history.current.fileData() == profile.fileData())
  }

  @Test func pinchAndRotationUseTheWholeCircle() throws {
    let control = Control(
      id: "zoom", label: "Zoom",
      kind: .pinchRotate(PinchRotateControl(center: point(1, 0), radius: 0.2, zoomOut: [.key(27)])))
    let fit = ControlFit(control, aspect: portrait.aspect)
    #expect(fit.adjustment == .moved)
    #expect(fit.handles.map(\.1) == [point(0.6, 0.2), point(1, 0.2)])
    var engine = ControlEngine()
    _ = engine.setDisplaySize(width: 400, height: 800)
    _ = try engine.load(ControlProfile(name: "Game", controls: [control]))
    let down = engine.handle(.keyDown(27), at: 0).updates
    #expect(down.events == [.down(400, 160), .down(80, 160)])
    let turn = engine.handle(.rotate(degrees: -90, phase: .began), at: 0).updates
    #expect(Array(turn.suffix(2)).events == [.move(240, 320), .move(240, 0)])
  }

  @Test func oversizedCirclesRecoverAndMovingDoesNotSaveTheirTemporarySize() throws {
    for control in [joystick(), pinchControl()] {
      let fit = ControlFit(control, aspect: 0.25)
      #expect(fit.adjustment == .smaller)
      #expect(fit.handles.map(\.1) == [point(0.5, 0.5), point(1, 0.5)])
      let narrow = ControlPlacement(size: CGSize(width: 100, height: 400))
      #expect(narrow.moving(control, .radius, by: CGSize(width: 1, height: 0)) == control)
      let shifted = narrow.moving(control, .body, by: CGSize(width: 0, height: 10))
      #expect(shifted.handles(aspect: 0.25).first?.1 == point(0.5, 0.525))
      let radius = shifted.handles(aspect: 1)[1].1.x - 0.5
      #expect(abs(radius - (control.type == .joystick ? 0.2 : 0.4)) < 1e-9)
      #expect(ControlFit(control, aspect: 2).control == control)
    }
    var engine = ControlEngine()
    _ = try engine.load(ControlProfile(name: "Game", controls: [pinchControl()]))
    _ = engine.setDisplaySize(width: 100, height: 400)
    let pinch = engine.handle(.magnify(-0.2, phase: .began), at: 0).updates
    #expect(pinch.events == [.down(100, 200), .down(0, 200), .move(90, 200), .move(10, 200)])
  }

  @Test func swipeMovesBothEndsBeforeShortening() throws {
    let control = swipe(point(0.1, 1), angle: 180, distance: 0.3)
    let fit = ControlFit(control, aspect: portrait.aspect)
    #expect(fit.adjustment == .moved)
    #expect(fit.handles.map(\.1) == [point(0.6, 1), point(0, 1)])
    let blocked = CGSize(width: -1, height: 0)
    #expect(portrait.moving(control, .body, by: blocked) == control)
    #expect(portrait.moving(control, .end, by: blocked) == control)
    let edit = portrait.moving(control, .end, by: CGSize(width: 40, height: 0))
    guard case .swipe(let body) = edit.kind else {
      Issue.record("Lost swipe")
      return
    }
    #expect(body.from == point(0.6, 1))
    #expect(body.distance == 0.25)
    #expect(body.angle == 180)
  }

  @Test(arguments: [45.0, 135, 225, 315])
  func diagonalSwipeUsesTheLongestStrokeAtItsAngle(angle: Double) throws {
    let control = swipe(point(0.5, 0.5), angle: angle, distance: 2)
    let fit = ControlFit(control, aspect: portrait.aspect)
    #expect(fit.adjustment == .smaller)
    let points = fit.handles.map { portrait.position($0.1) }
    let dx = points[1].x - points[0].x
    let dy = points[1].y - points[0].y
    #expect(abs(abs(dx) - 400) < 1e-9)
    #expect(abs(abs(dy) - 400) < 1e-9)
    #expect((dx > 0) == (angle == 45 || angle == 315))
    #expect((dy > 0) == (angle < 180))
    for dx in [-1.0, 1] {
      #expect(portrait.moving(control, .body, by: CGSize(width: dx, height: 0)) == control)
    }
    var engine = ControlEngine()
    _ = engine.setDisplaySize(width: 400, height: 800)
    _ = try engine.load(ControlProfile(name: "Game", controls: [control]))
    let start = engine.handle(.keyDown(Keys.e), at: 0).updates
    let end = engine.handle(.tick, at: 0.15).updates
    #expect(start.events == [.down(points[0].x, points[0].y)])
    #expect(end.events == [.move(points[1].x, points[1].y), .up(points[1].x, points[1].y)])
  }

  @Test func resizingBackRestoresTheSameProfileBytesAndGesture() throws {
    let profile = ControlProfile(
      name: "Game",
      controls: [joystick(), pinchControl(), swipe(point(0.3, 0.4), angle: 0, distance: 1)])
    let bytes = try profile.fileData()
    var engine = ControlEngine()
    _ = try engine.load(ControlProfile.load(from: bytes))
    for width in [1600.0, 800, 400, 4, 0, 400, 800, 1600] {
      _ = engine.setDisplaySize(width: width, height: 800)
      #expect(try engine.profile.fileData() == bytes)
      guard width > 0 else { continue }
      for control in profile.controls {
        let fit = ControlFit(control, aspect: width / 800)
        #expect(fit.handles.allSatisfy { (0...1).contains($0.1.x) && (0...1).contains($0.1.y) })
        if width == 1600 { #expect(fit.control == control) }
      }
    }
    let down = engine.handle(.keyDown(Keys.e), at: 0).updates
    let end = engine.handle(.tick, at: 0.15).updates
    #expect(down.events == [.down(480, 320)])
    #expect(end.events == [.move(1280, 320), .up(1280, 320)])
  }
}
