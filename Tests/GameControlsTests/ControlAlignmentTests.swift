import Foundation
import Testing

@testable import GameControls

#if canImport(CoreGraphics)
  import CoreGraphics
#endif

struct ControlAlignmentTests {
  private let surface = ControlPlacement(size: CGSize(width: 800, height: 400))
  private let moving = tapButton("a", 0.25, 0.25)
  private let row = tapButton("b", 0.75, 0.5)
  private let column = tapButton("c", 0.5, 0.75)

  private func drag(
    _ dx: Double, _ dy: Double, _ references: [Control],
    keeping: [ControlGuide] = [], snapping: Bool = true, option: Bool = false
  ) -> (control: Control, guides: [ControlGuide]) {
    surface.dragging(
      moving, .body, by: CGSize(width: dx, height: dy),
      in: ControlProfile(name: "Test", controls: [moving] + references),
      snapping: snapping, option: option, keeping: keeping)
  }

  @Test(arguments: [1.0, 2.0])
  func snapAndReleaseUseTheDraggedPictureInPoints(scale: Double) {
    let layout = ControlPlacement(size: CGSize(width: 800 * scale, height: 400 * scale))
    let profile = ControlProfile(name: "Game", controls: [moving, row])
    func move(_ offset: Double, keeping: [ControlGuide] = []) -> [ControlGuide] {
      layout.dragging(
        moving, .body, by: CGSize(width: 0, height: 100 * scale + offset), in: profile,
        snapping: true, option: false, keeping: keeping
      ).guides
    }
    let match = [ControlGuide(.row, reference: row.id)]
    #expect(move(4) == match)
    #expect(move(4.1).isEmpty)
    #expect(move(-6, keeping: match) == match)
    #expect(move(-6.1, keeping: match).isEmpty)
  }

  @Test func closestReachableTargetWinsAndTiesFollowProfileOrder() {
    let above = tapButton("above", 0.9, 0.495)
    let below = tapButton("below", 0.8, 0.505)
    #expect(drag(0, 100, [above, below]).guides.first?.reference == "above")
    #expect(drag(0, 100, [below, above]).guides.first?.reference == "below")
    #expect(drag(0, 99, [below, above]).guides.first?.reference == "above")
    let held = [ControlGuide(.row, reference: "below")]
    #expect(drag(0, 99, [above, below], keeping: held).guides == held)
    #expect(drag(1, 10, []).guides.isEmpty)
    #expect(drag(0, 0, [tapButton("near", 0.75, 0.255)]).guides.isEmpty)
  }

  @Test func axesCanMatchDifferentControlsWithoutStacking() {
    let matched = drag(197, 98, [row, column])
    #expect(matched.control.alignmentCenter(aspect: 2) == point(0.5, 0.5))
    #expect(matched.guides == [.init(.row, reference: "b"), .init(.column, reference: "c")])
    let occupied = tapButton("occupied", 0.5, 0.5)
    for references in [[occupied], [row, column, occupied]] {
      let result = drag(197, 98, references)
      #expect(result.guides.count == 1)
      #expect(result.control.alignmentCenter(aspect: 2) != point(0.5, 0.5))
    }
  }

  @Test func bypassReleasesAnExistingMatchAndNudgesStayPrecise() {
    let matches = drag(200, 100, [row, column]).guides
    let free = surface.moving(moving, .body, by: CGSize(width: 197, height: 98))
    for result in [
      drag(197, 98, [row, column], keeping: matches, snapping: false),
      drag(197, 98, [row, column], keeping: matches, option: true),
    ] {
      #expect(result.control == free)
      #expect(result.guides.isEmpty)
    }
    let nudged = surface.moving(row, .body, by: CGSize(width: 0, height: 1))
    #expect(nudged.alignmentCenter(aspect: 2)?.y == 0.5025)
  }

  @Test func handlesAndGesturesAreExcluded() {
    for type in [ControlType.swipe, .macro, .pinchRotate, .tilt, .shake] {
      let control = Control.make(type, id: "other", at: point(0.5, 0.5))
      #expect(control.alignmentCenter(aspect: 2) == nil)
      #expect(drag(197, 99, [control]).guides.isEmpty)
    }
    for (type, handle) in [(ControlType.joystick, ControlHandle.radius), (.mouseLook, .corner)] {
      let control = Control.make(type, id: "other", at: point(0.5, 0.5))
      let delta = CGSize(width: 3, height: 0)
      let result = surface.dragging(
        control, handle, by: delta, in: ControlProfile(name: "Test", controls: [control, row]),
        snapping: true, option: false, keeping: [])
      #expect(result.guides.isEmpty)
      #expect(result.control == surface.moving(control, handle, by: delta))
    }
  }

  @Test func commandsUseTheFittedStickAndLeaveItsReferenceUnchanged() throws {
    let stick = joystick()
    let profile = ControlProfile(name: "Game", controls: [moving, stick])
    var history = ProfileHistory(profile)
    var draft = profile
    draft.controls[0] = try #require(moving.aligned(.column, with: stick, aspect: 0.5))
    #expect(draft.controls[0].alignmentCenter(aspect: 0.5) == point(0.4, 0.25))
    #expect(draft.controls[1] == stick)
    history.change(to: draft)
    history.undo()
    #expect(try history.current.fileData() == profile.fileData())
    let moved = try #require(stick.aligned(.row, with: moving, aspect: 0.5))
    #expect(moved.alignmentCenter(aspect: 0.5) == point(0.4, 0.25))
    #expect(moved.alignmentCenter(aspect: 2) == point(0.2, 0.25))
    #expect(stick.aligned(.row, with: row, aspect: 0.5) == stick)
    #expect(stick.aligned(.column, with: moving, aspect: 0.5) == nil)
  }

  @Test func matchingOneAxisKeepsTheOtherStoredCoordinateAfterTurning() throws {
    let tall = 360.0 / 800
    let stick = Control.make(.joystick, id: "move", at: point(0.099, 0.5))
    let visible = try #require(stick.alignmentCenter(aspect: tall))
    #expect((visible.x * 1000).rounded() == 267)
    let matched = try #require(stick.aligned(.row, with: column, aspect: tall))
    #expect(matched.alignmentCenter(aspect: tall) == point(visible.x, 0.75))
    #expect(matched.alignmentCenter(aspect: 2) == point(0.099, 0.75))

    let high = Control.make(.joystick, id: "move", at: point(0.5, 0.099))
    let across = try #require(high.aligned(.column, with: row, aspect: 2))
    #expect(across.alignmentCenter(aspect: 2) == point(0.75, 0.12))
    #expect(across.storedHandles(aspect: 2).first?.1 == point(0.75, 0.099))
  }

  @Test func draggingPastTheEdgeReleasesANearbyRow() {
    let layout = ControlPlacement(size: CGSize(width: 640, height: 360))
    let stick = joystick()
    let near = tapButton("near", 0.75, 0.205)
    let profile = ControlProfile(name: "Test", controls: [stick, near])
    func move(_ dy: Double, keeping: [ControlGuide] = []) -> (
      control: Control, guides: [ControlGuide]
    ) {
      layout.dragging(
        stick, .body, by: CGSize(width: 0, height: dy), in: profile,
        snapping: true, option: false, keeping: keeping)
    }
    let matched = move(-106)
    #expect(matched.guides == [ControlGuide(.row, reference: "near")])
    #expect(move(-112, keeping: matched.guides).guides == matched.guides)
    let released = move(-113, keeping: matched.guides)
    #expect(released.guides.isEmpty)
    #expect(released.control.alignmentCenter(aspect: layout.aspect) == point(0.2, 0.2))
    #expect(move(-180).guides.isEmpty)
  }

  @Test func returningToAFittedCenterKeepsTheStoredPosition() {
    let stick = joystick()
    let portrait = ControlPlacement(size: CGSize(width: 400, height: 800))
    let drag = portrait.dragging(
      stick, .body, by: CGSize(width: 0, height: 4),
      in: ControlProfile(name: "Game", controls: [stick, row]),
      snapping: true, option: false, keeping: [])
    #expect(drag.guides == [.init(.row, reference: row.id)])
    #expect(drag.control == stick)
  }

  @Test func impossibleMatchesAreSkippedForSticksAndRegions() {
    for type in [ControlType.joystick, .mouseLook] {
      let control = Control.make(type, id: "area", at: point(0.5, 0.5))
      let edge = type == .joystick ? 0.12 : 0.25
      let impossible = tapButton("blocked", 0.8, edge - 0.0025)
      let reachable = tapButton("possible", 0.8, edge + 0.005)
      #expect(control.aligned(.row, with: impossible, aspect: 2) == nil)
      let result = surface.dragging(
        control, .body, by: CGSize(width: 0, height: (edge - 0.5) * 400),
        in: ControlProfile(name: "Test", controls: [control, impossible, reachable]),
        snapping: true, option: false, keeping: [])
      #expect(result.guides == [.init(.row, reference: reachable.id)])
    }
  }
}
