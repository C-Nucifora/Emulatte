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
    let fit = ControlFit(stick, aspect: portrait.aspect, displayed: portrait.size)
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

  @Test func onlyTheJoystickMovesOrShrinks() {
    for control in [pinchControl(), swipe(point(0.9, 0.5), angle: 0, distance: 1)] {
      let fit = ControlFit(control, aspect: 0.25, displayed: CGSize(width: 100, height: 400))
      #expect(fit.control == control)
      #expect(fit.adjustment == nil)
    }
  }

  @Test func onlyTheNoticeDependsOnOnePointInTheGameWindow() {
    var control = joystick()
    guard case .joystick(var body) = control.kind else {
      Issue.record("Lost joystick")
      return
    }
    body.radius = 0.125
    body.center = point(0.25, 0.5)
    control.kind = .joystick(body)
    func fit(_ width: Double, scale: Double = 1) -> ControlFit {
      ControlFit(
        control, aspect: width / 800, displayed: CGSize(width: width * scale, height: 800 * scale))
    }
    // At 400 points across, the left edge just touches the side.
    #expect(fit(400).adjustment == nil)
    #expect(fit(399).adjustment == nil)
    #expect(fit(399).control != control)
    #expect(fit(396).adjustment == .moved)
    #expect(fit(396, scale: 0.5).adjustment == nil)
    #expect(fit(396, scale: 0.5).control == fit(396).control)

    body.center = point(0.5, 0.5)
    control.kind = .joystick(body)
    #expect(fit(200).control == control)
    #expect(fit(199).control != control)
    #expect(fit(199).adjustment == nil)
    #expect(fit(198).adjustment == .smaller)
    #expect(fit(198, scale: 0.5).adjustment == nil)
  }

  @Test func movingAnOversizedStickPreservesItsStoredSize() {
    let control = joystick()
    let fit = ControlFit(control, aspect: 0.25, displayed: CGSize(width: 100, height: 400))
    #expect(fit.adjustment == .smaller)
    #expect(fit.handles.map(\.1) == [point(0.5, 0.5), point(1, 0.5)])
    let narrow = ControlPlacement(size: CGSize(width: 100, height: 400))
    let grip = PlacementTarget(control.id, .radius)
    let profile = ControlProfile(name: "Game", controls: [control])
    #expect(
      narrow.hitTest(
        CGPoint(x: 100, y: 200), in: profile, sizes: [grip: CGSize(width: 24, height: 24)]) == grip)
    #expect(narrow.moving(control, .radius, by: CGSize(width: 1, height: 0)) == control)
    let shifted = narrow.moving(control, .body, by: CGSize(width: 0, height: 10))
    #expect(shifted.handles(aspect: 0.25).first?.1 == point(0.5, 0.525))
    #expect(abs(shifted.handles(aspect: 1)[1].1.x - 0.7) < 1e-9)
    #expect(ControlFit(control, aspect: 2).control == control)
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
        if control.type == .joystick {
          #expect(fit.handles.allSatisfy { (0...1).contains($0.1.x) && (0...1).contains($0.1.y) })
        } else {
          #expect(fit.control == control)
        }
        if width == 1600 { #expect(fit.control == control) }
      }
    }
    let down = engine.handle(.keyDown(Keys.e), at: 0).updates
    let end = engine.handle(.tick, at: 0.15).updates
    #expect(down.events == [.down(480, 320)])
    #expect(end.events == [.move(1280, 320), .up(1280, 320)])
  }
}
