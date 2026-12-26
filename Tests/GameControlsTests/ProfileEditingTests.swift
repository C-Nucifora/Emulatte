#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Testing

@testable import GameControls

@Suite("Profile editing")
struct ProfileEditingTests {
  @Test func theBlankCanvasFitsTheDisplayWithoutReadingAPicture() {
    let space = CGSize(width: 640, height: 640)
    let phone = ControlCanvas(displaySize: CGSize(width: 720, height: 1280))
    let game = ControlCanvas(displaySize: CGSize(width: 1920, height: 1080))
    #expect(phone.fitted(in: space) == CGSize(width: 360, height: 640))
    #expect(game.fitted(in: space) == CGSize(width: 640, height: 360))
    #expect(ControlCanvas(displaySize: .zero).aspect == game.aspect)
    var button = Control.make(.tap, id: "tap", at: point(0.5, 0.5))
    button.drag(.body, to: point(0.2, 0.8), aspect: phone.aspect)
    #expect(button.handles(aspect: phone.aspect).first?.1 == point(0.2, 0.8))
  }

  private func isValid(_ control: Control) -> Bool {
    (try? ControlProfile(name: "n", controls: [control]).validate()) != nil
  }

  private func made(_ type: ControlType, _ x: Double = 0.5, _ y: Double = 0.5) -> Control {
    Control.make(type, id: "c", at: point(x, y))
  }

  @Test(arguments: ControlType.allCases)
  func newControlsAreValidAnywhere(type: ControlType) {
    for spot in [point(0, 0), point(1, 1), point(0.5, 0.5), point(-3, 7)] {
      let control = Control.make(type, id: "c", at: spot)
      #expect(control.type == type)
      #expect(isValid(control), "\(type) at \(spot)")
    }
  }

  private static func setting(_ index: Int) -> (ClosedRange<Double>, (Double) -> Control) {
    let spot = point(0.5, 0.5)
    func joystick(_ change: (inout JoystickControl) -> Void) -> Control {
      var body = JoystickControl(
        center: spot, radius: 0.1, up: [], down: [], left: [], right: [])
      change(&body)
      return Control(id: "c", label: "c", kind: .joystick(body))
    }
    func look(_ change: (inout MouseLookControl) -> Void) -> Control {
      var body = MouseLookControl(
        region: ControlRegion(x: 0, y: 0, width: 0.5, height: 0.5), toggle: [])
      change(&body)
      return Control(id: "c", label: "c", kind: .mouseLook(body))
    }
    func swipe(_ change: (inout SwipeControl) -> Void) -> Control {
      var body = SwipeControl(from: spot, angle: 0, distance: 0.2, bindings: [])
      change(&body)
      return Control(id: "c", label: "c", kind: .swipe(body))
    }
    func pinch(_ change: (inout PinchRotateControl) -> Void) -> Control {
      var body = PinchRotateControl(center: spot, radius: 0.2)
      change(&body)
      return Control(id: "c", label: "c", kind: .pinchRotate(body))
    }
    func macro(_ step: MacroStep) -> Control {
      Control(id: "c", label: "c", kind: .macro(MacroControl(bindings: [], steps: [step])))
    }
    switch index {
    case 0:
      return (
        ControlLimits.tapsPerSecond,
        {
          Control(
            id: "c", label: "c",
            kind: .turbo(TurboControl(at: spot, bindings: [], tapsPerSecond: $0)))
        }
      )
    case 1: return (ControlLimits.joystickRadius, { v in joystick { $0.radius = v } })
    case 2: return (ControlLimits.deadZone, { v in joystick { $0.deadZone = v } })
    case 3: return (ControlLimits.travelTime, { v in joystick { $0.travelTime = v } })
    case 4: return (ControlLimits.regionSide, { v in look { $0.region.width = v } })
    case 5: return (ControlLimits.regionSide, { v in look { $0.region.height = v } })
    case 6: return (ControlLimits.sensitivity, { v in look { $0.sensitivity = v } })
    case 7: return (ControlLimits.stickSpeed, { v in look { $0.stickSpeed = v } })
    case 8: return (ControlLimits.deadZone, { v in look { $0.deadZone = v } })
    case 9: return (ControlLimits.swipeAngle, { v in swipe { $0.angle = v } })
    case 10: return (ControlLimits.swipeDistance, { v in swipe { $0.distance = v } })
    case 11: return (ControlLimits.swipeDuration, { v in swipe { $0.duration = v } })
    case 12: return (ControlLimits.pinchRadius, { v in pinch { $0.radius = v } })
    case 13: return (ControlLimits.zoomSpeed, { v in pinch { $0.zoomSpeed = v } })
    case 14: return (ControlLimits.rotationSpeed, { v in pinch { $0.rotationSpeed = v } })
    case 15: return (ControlLimits.stepDuration, { macro(.tap(at: spot, duration: $0)) })
    case 16:
      return (ControlLimits.stepDuration, { macro(.swipe(from: spot, to: spot, duration: $0)) })
    default: return (ControlLimits.waitDuration, { macro(.wait(duration: $0)) })
    }
  }

  @Test(arguments: 0..<18)
  func limitsMatchValidation(index: Int) {
    let (range, make) = Self.setting(index)
    #expect(isValid(make(range.lowerBound)))
    #expect(isValid(make(range.upperBound)))
    #expect(!isValid(make(range.lowerBound - 0.001)))
    #expect(!isValid(make(range.upperBound + 0.001)))
  }

  @Test(arguments: ControlType.allCases)
  func bindingsCanBeReadAndSet(type: ControlType) {
    var control = made(type)
    for (offset, role) in control.bindingRoles.enumerated() {
      control.setBindings([.key(UInt16(70 + offset))], for: role)
    }
    for (offset, role) in control.bindingRoles.enumerated() {
      #expect(control.bindings(for: role) == [.key(UInt16(70 + offset))])
    }
    #expect(control.allBindings.count == control.bindingRoles.count)
    #expect(isValid(control))
  }

  @Test(arguments: ControlType.allCases)
  func movingStaysOnTheDisplay(type: ControlType) {
    var control = made(type)
    for move in [(9.0, 9.0), (-9.0, -9.0), (0.3, -0.2), (.nan, 0)] {
      control.move(dx: move.0, dy: move.1)
      #expect(isValid(control), "\(type) after \(move)")
    }
    for (handle, _) in control.handles(aspect: 2) {
      for target in [point(5, 5), point(-5, -5), point(0.5, 0.5)] {
        control.drag(handle, to: target, aspect: 2)
        #expect(isValid(control), "\(type) \(handle) to \(target)")
      }
    }
  }

  @Test func movingKeepsTheShape() throws {
    var control = Control.make(.macro, id: "m", at: point(0.2, 0.2))
    control.kind = .macro(
      MacroControl(
        bindings: [],
        steps: [
          .tap(at: point(0.2, 0.2), duration: 0.1), .wait(duration: 1),
          .swipe(from: point(0.4, 0.4), to: point(0.8, 0.6), duration: 0.1),
        ]))
    // Stops when the right-most point reaches the edge.
    control.move(dx: 0.5, dy: 0)
    let xs = control.handles(aspect: 1).map { ($0.1.x * 100).rounded() / 100 }
    #expect(xs == [0.4, 0.6, 1])
  }

  @Test func handlesResize() throws {
    var stick = made(.joystick)
    stick.drag(.radius, to: point(0.6, 0.5), aspect: 2)
    guard case .joystick(let body) = stick.kind else { return }
    #expect(abs(body.radius - 0.2) < 1e-9)

    var swipe = made(.swipe)
    // Straight up by a quarter of the height.
    swipe.drag(.end, to: point(0.5, 0.25), aspect: 2)
    guard case .swipe(let swiped) = swipe.kind else { return }
    #expect(abs(swiped.angle - 270) < 1e-9)
    #expect(abs(swiped.distance - 0.25) < 1e-9)
    let end = try #require(swipe.handles(aspect: 2).last?.1)
    #expect(abs(end.x - 0.5) < 1e-9 && abs(end.y - 0.25) < 1e-9)

    var look = made(.mouseLook)
    look.drag(.corner, to: point(1, 0.9), aspect: 2)
    guard case .mouseLook(let looked) = look.kind else { return }
    #expect(abs(looked.region.width - 0.7) < 1e-9)
    #expect(abs(looked.region.height - 0.65) < 1e-9)
  }

  @Test func numbersNewControls() {
    let profile = ControlProfile(
      name: "n", controls: [tapButton("tap-1", 0, 0), tapButton("tap-3", 0, 0)])
    #expect(profile.unusedID(prefix: "tap") == "tap-2")
    #expect(profile.unusedID(prefix: "fire") == "fire-1")
  }

  /// A key none of the helpers bind.
  private let toggleKey: UInt16 = 99

  private func warnings(_ controls: [Control]) -> [ProfileWarning] {
    ControlProfile(name: "n", controls: controls).warnings(toggleKey: toggleKey)
  }

  @Test func warnsAboutSharedBindings() {
    let clash = warnings([tapButton("a", 0, 0, .key(5)), tapButton("b", 0, 0, .key(5))])
    #expect(clash == [.shared(.key(5), controls: ["a", "b"])])
    // Twice in one list is harmless. Two directions of one stick are not.
    #expect(warnings([tapButton("a", 0, 0, .key(5), .key(5))]).isEmpty)
    var stick = joystick(stick: nil)
    stick.setBindings([.key(Keys.w)], for: .down)
    #expect(warnings([stick]) == [.shared(.key(Keys.w), controls: ["move"])])
  }

  @Test func allowsOneButtonToFireAndToClickInMenus() {
    let menu = tapButton("menu", 0, 0, .mouse(.right))
    var fire = fireButton()
    fire.setBindings([.mouse(.right)], for: .main)
    // Fire first: it takes the button while captured, the tap while free.
    #expect(warnings([mouseLook(), fire, menu]).isEmpty)
    // The tap first leaves fire with nothing.
    #expect(
      warnings([mouseLook(), menu, fire]) == [.shared(.mouse(.right), controls: ["menu", "fire"])])
  }

  @Test func warnsAboutInputsThatNeverArrive() {
    #expect(warnings([tapButton("a", 0, 0, .key(toggleKey))]) == [.toggleKey(control: "a")])
    #expect(warnings([tapButton("a", 0, 0, .key(53))]).isEmpty)
    #expect(warnings([mouseLook(), tapButton("a", 0, 0, .key(53))]).contains(.escape(control: "a")))
    #expect(warnings([tapButton("a", 0, 0, .key(55))]) == [.command(control: "a")])
    #expect(warnings([fireButton()]) == [.fireNeedsMouseLook(control: "fire")])
    #expect(
      warnings([tapButton("a", 0, 0, .mouse(.left))]) == [.takesLeftClick(control: "a")])
    var look = made(.mouseLook)
    look.setBindings([], for: .main)
    #expect(warnings([look]) == [.noCaptureBinding(control: "c")])
  }

  /// How the editor opens with changes that a forced close left unsaved.
  @Test func aDraftComesBackAsAnUnsavedChange() {
    let saved = ControlProfile(name: "Saved")
    let draft = ControlProfile(name: "Draft", controls: [tapButton("a", 0.5, 0.5, .key(1))])
    var history = ProfileHistory(saved)
    history.change(to: draft)
    #expect(history.current == draft && history.saved == saved)
    #expect(history.hasUnsavedChanges)
    // Reverting drops the draft, and saving keeps it.
    history.revert()
    #expect(history.current == saved && !history.hasUnsavedChanges)
    history.undo()
    history.markSaved()
    #expect(history.saved == draft && !history.hasUnsavedChanges)

    // A draft equal to the saved profile is no change at all.
    var same = ProfileHistory(saved)
    same.change(to: saved)
    #expect(!same.hasUnsavedChanges && !same.canUndo)
  }

  @Test func undoesAndRedoes() {
    let first = ControlProfile(name: "1")
    let second = ControlProfile(name: "2")
    let third = ControlProfile(name: "3")
    var history = ProfileHistory(first)
    #expect(!history.canUndo && !history.canRedo && !history.hasUnsavedChanges)
    history.change(to: first)
    #expect(!history.canUndo)

    history.change(to: second)
    history.change(to: third)
    #expect(history.hasUnsavedChanges)
    history.undo()
    #expect(history.current == second)
    history.redo()
    #expect(history.current == third)
    history.undo()
    history.change(to: ControlProfile(name: "4"))
    #expect(!history.canRedo)
  }

  @Test func mergesTheStepsOfOneDrag() {
    var history = ProfileHistory(ControlProfile(name: "0"))
    for step in 1...5 { history.change(to: ControlProfile(name: "\(step)"), merging: "drag") }
    history.endMerge()
    history.change(to: ControlProfile(name: "6"), merging: "drag")
    history.undo()
    #expect(history.current.name == "5")
    history.undo()
    #expect(history.current.name == "0")
    #expect(!history.canUndo)
  }

  @Test func revertsToWhatWasSaved() {
    var history = ProfileHistory(ControlProfile(name: "1"))
    history.change(to: ControlProfile(name: "2"))
    history.markSaved()
    #expect(!history.hasUnsavedChanges)
    history.change(to: ControlProfile(name: "3"))
    history.revert()
    #expect(history.current.name == "2")
    #expect(!history.hasUnsavedChanges)
    history.undo()
    #expect(history.current.name == "3")
  }
}
