#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import GameControls

struct ControlPlacementTests {
  let landscape = ControlPlacement(size: CGSize(width: 800, height: 400))
  let portrait = ControlPlacement(size: CGSize(width: 400, height: 800))

  @Test func resizeAndRotationUseTheVisiblePicture() {
    let spot = point(0.25, 0.75)
    let phone = ControlCanvas(displaySize: CGSize(width: 400, height: 800))
    let small = ControlPlacement(size: phone.fitted(in: CGSize(width: 500, height: 400)))
    #expect(small.position(spot) == CGPoint(x: 50, y: 300))
    #expect(portrait.position(spot) == CGPoint(x: 100, y: 600))
    #expect(landscape.position(spot) == CGPoint(x: 200, y: 300))
    let tap = Control.make(.tap, id: "tap", at: spot)
    for layout in [small, portrait, landscape] {
      let offset = CGSize(width: layout.size.width / 4, height: -layout.size.height / 4)
      let next = layout.moving(tap, .body, by: offset)
      #expect(next.handles(aspect: layout.aspect).first?.1 == point(0.5, 0.5))
    }
    #expect(ControlPlacement(size: .zero).moving(tap, .body, by: portrait.size) == tap)
  }

  @Test func hitTestFollowsDrawingOrderAndRejectsMargins() {
    let center = point(0.5, 0.5)
    let tap = Control.make(.tap, id: "tap", at: center)
    let look = Control.make(.mouseLook, id: "look", at: center)
    let profile = ControlProfile(name: "test", controls: [tap, look])
    let target = PlacementTarget("tap", .body)
    let corner = PlacementTarget("look", .corner)
    let sizes = [target: CGSize(width: 80, height: 24), corner: CGSize(width: 24, height: 24)]
    func pick(_ x: Double, _ y: Double) -> PlacementTarget? {
      landscape.hitTest(CGPoint(x: x, y: y), in: profile, sizes: sizes)
    }
    #expect(pick(437, 200) == target)
    #expect(pick(444, 200) == PlacementTarget("look", .body))
    #expect(pick(556, 298) == corner)
    #expect(pick(0, 0) == nil)
    #expect(pick(-1, 0) == nil)
  }

  @Test func resizeGripRemainsReachableAfterTurningThePhone() throws {
    let zoom = Control.make(.pinchRotate, id: "zoom", at: point(0.75, 0.5))
    let end = try #require(zoom.handles(aspect: portrait.aspect).last?.1)
    #expect(portrait.position(end) == CGPoint(x: 400, y: 400))
    let profile = ControlProfile(name: "test", controls: [zoom])
    let grip = PlacementTarget("zoom", .radius)
    #expect(
      portrait.hitTest(
        CGPoint(x: 400, y: 400), in: profile,
        sizes: [grip: CGSize(width: 24, height: 24)]) == grip)
    let smaller = portrait.moving(zoom, .radius, by: CGSize(width: -40, height: 0))
    guard case .pinchRotate(let body) = smaller.kind else {
      Issue.record("Lost zoom")
      return
    }
    #expect(body.center == point(0.6, 0.5))
    #expect(abs(body.radius - 0.15) < 0.00001)
  }

  @MainActor
  @Test func placementRequiresAnAvailableGameAndAnIdleEditor() {
    let availability = PlacementAvailability()
    let profile = ControlProfile(name: "test", controls: [.make(.tap, id: "tap", at: point(0.5, 0.5))])
    for ready in [false, true] {
      availability.hasLivePicture = ready
      for sheet in [false, true] {
        availability.hasGameSheet = sheet
        for busy in [false, true] {
          #expect(availability.allows(profile, busy: busy) == (ready && !sheet && !busy))
          #expect(!availability.allows(nil, busy: busy))
          #expect(!availability.allows(ControlProfile(name: "empty"), busy: busy))
        }
      }
    }
  }

  @Test func motionAndWaitingAloneHaveNoPlacement() {
    var profile = ControlProfile(
      name: "test",
      controls: [
        .make(.tilt, id: "tilt", at: point(0, 0)), .make(.shake, id: "shake", at: point(0, 0)),
        Control(
          id: "wait", label: "",
          kind: .macro(MacroControl(bindings: [], steps: [.wait(duration: 1)]))),
      ])
    #expect(!profile.hasPositions)
    #expect(landscape.next(after: nil, in: profile, backwards: false) == nil)
    profile.controls.append(.make(.fire, id: "fire", at: point(0.9, 0.5)))
    #expect(profile.hasPositions)
  }

  @Test func keyboardVisitsEveryPositionIncludingOverlappingMacroSteps() {
    let spot = point(0.5, 0.5)
    let macro = Control(
      id: "m", label: "",
      kind: .macro(
        MacroControl(
          bindings: [],
          steps: [
            .tap(at: spot, duration: 0.1), .wait(duration: 1),
            .swipe(from: spot, to: spot, duration: 0.1),
          ])))
    let profile = ControlProfile(
      name: "test",
      controls: [
        .make(.tilt, id: "t", at: spot), macro, .make(.joystick, id: "j", at: spot),
      ])
    var selection: PlacementTarget?
    for target in [
      PlacementTarget("m", .step(0)), PlacementTarget("m", .step(2)),
      PlacementTarget("m", .stepEnd(2)), PlacementTarget("j", .body),
      PlacementTarget("j", .radius), PlacementTarget("m", .step(0)),
    ] {
      selection = portrait.next(after: selection, in: profile, backwards: false)
      #expect(selection == target)
    }
    #expect(
      portrait.next(after: selection, in: profile, backwards: true) == PlacementTarget("j", .radius)
    )
    let moved = portrait.moving(macro, .stepEnd(2), by: CGSize(width: 4, height: 0))
    #expect(moved.handles(aspect: portrait.aspect).map(\.1) == [spot, spot, point(0.51, 0.5)])
  }

  @Test func placementBlocksBothPathsAndDoesNotGrantFocusOnExit() {
    for active in [false, true] {
      #expect(!GameInputMode.place.acceptsInput(active: active))
      #expect(GameInputMode.play.acceptsInput(active: active) == active)
      for recording in [false, true] {
        #expect(!GameInputMode.place.acceptsMapping(focused: active, recording: recording))
        #expect(
          GameInputMode.play.acceptsMapping(focused: active, recording: recording)
            == (active && !recording))
      }
    }
  }
}
