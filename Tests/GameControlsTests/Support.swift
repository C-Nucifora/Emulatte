import Foundation
import Testing

@testable import GameControls

/// An engine on a 1000 by 500 display that checks every update it gets back.
struct Rig {
  static let width = 1000.0
  static let height = 500.0

  var engine = ControlEngine()
  var time = 0.0
  /// Where each finger that is down was last put.
  var fingers: [Int: Spot] = [:]

  init(_ controls: [Control]) throws {
    _ = engine.setDisplaySize(width: Self.width, height: Self.height)
    let updates = try engine.load(ControlProfile(name: "Test", controls: controls))
    #expect(updates.isEmpty)
  }

  @discardableResult
  mutating func send(_ input: GameInput, at moment: Double? = nil) -> [ContactUpdate] {
    time = moment ?? time
    let response = engine.handle(input, at: time)
    check(response.updates)
    return response.updates
  }

  /// Whether a control used the input.
  mutating func uses(_ input: GameInput) -> Bool {
    let response = engine.handle(input, at: time)
    check(response.updates)
    return response.consumed
  }

  @discardableResult
  mutating func tick(_ moment: Double) -> [ContactUpdate] {
    send(.tick, at: moment)
  }

  /// Ticks at 60 Hz.
  @discardableResult
  mutating func run(seconds: Double) -> [ContactUpdate] {
    let start = time
    var updates: [ContactUpdate] = []
    for frame in 1...max(1, Int((seconds * 60).rounded())) {
      updates += tick(start + Double(frame) / 60)
    }
    return updates
  }

  mutating func check(_ updates: [ContactUpdate]) {
    for update in updates {
      let isDown = fingers[update.id] != nil
      let isExpected = update.phase == .down ? !isDown : isDown
      #expect(isExpected, "\(update) is out of order")
      let isOnDisplay =
        (0...Self.width).contains(update.x) && (0...Self.height).contains(update.y)
      #expect(isOnDisplay, "\(update) is off the display")
      #expect((2..<12).contains(update.id))
      fingers[update.id] = update.phase == .up ? nil : Spot(update.x, update.y)
      let count = fingers.count
      #expect(count <= 10)
    }
    let held = fingers.count
    let reported = engine.contactCount
    #expect(held == reported)
  }
}

struct Spot: Equatable {
  var x: Double
  var y: Double

  init(_ x: Double, _ y: Double) {
    self.x = x
    self.y = y
  }
}

/// An update without its id, rounded so that arithmetic noise does not matter.
struct Event: Equatable, CustomStringConvertible {
  var phase: ContactPhase
  var x: Double
  var y: Double

  init(_ phase: ContactPhase, _ x: Double, _ y: Double) {
    self.phase = phase
    self.x = (x * 100).rounded() / 100
    self.y = (y * 100).rounded() / 100
  }

  static func down(_ x: Double, _ y: Double) -> Event { Event(.down, x, y) }
  static func move(_ x: Double, _ y: Double) -> Event { Event(.move, x, y) }
  static func up(_ x: Double, _ y: Double) -> Event { Event(.up, x, y) }

  var description: String { "\(phase)(\(x), \(y))" }
}

extension [ContactUpdate] {
  var events: [Event] { map { Event($0.phase, $0.x, $0.y) } }
  var phases: [ContactPhase] { map(\.phase) }
}

enum Keys {
  static let a: UInt16 = 0
  static let s: UInt16 = 1
  static let d: UInt16 = 2
  static let w: UInt16 = 13
  static let e: UInt16 = 14
  static let r: UInt16 = 15
  static let space: UInt16 = 49
  static let grave: UInt16 = 50
}

func point(_ x: Double, _ y: Double) -> ControlPoint { ControlPoint(x: x, y: y) }

func tapButton(_ id: String, _ x: Double, _ y: Double, _ bindings: InputBinding...) -> Control {
  Control(id: id, label: id, kind: .tap(ButtonControl(at: point(x, y), bindings: bindings)))
}

/// Centered on (200, 250) with a radius of 100 pixels.
func joystick(travelTime: Double = 0.1, stick: ControllerSide? = .left) -> Control {
  Control(
    id: "move", label: "Move",
    kind: .joystick(
      JoystickControl(
        center: point(0.2, 0.5), radius: 0.2, up: [.key(Keys.w)], down: [.key(Keys.s)],
        left: [.key(Keys.a)], right: [.key(Keys.d)], stick: stick, travelTime: travelTime)))
}

/// The right half of the display, anchored on (750, 250).
func mouseLook(
  sensitivity: Double = 1, invertY: Bool = false, stick: ControllerSide? = .right
) -> Control {
  Control(
    id: "look", label: "Look",
    kind: .mouseLook(
      MouseLookControl(
        region: ControlRegion(x: 0.5, y: 0, width: 0.5, height: 1), sensitivity: sensitivity,
        invertY: invertY, toggle: [.key(Keys.grave)], stick: stick)))
}

func fireButton() -> Control {
  Control(
    id: "fire", label: "Fire",
    kind: .fire(
      ButtonControl(at: point(0.9, 0.8), bindings: [.mouse(.left), .trigger(.right)])))
}

/// Centered on (500, 250). Fingers stay 60 to 200 pixels from the center.
func pinchControl() -> Control {
  Control(
    id: "pinch", label: "Zoom",
    kind: .pinchRotate(
      PinchRotateControl(
        center: point(0.5, 0.5), radius: 0.4, zoomIn: [.key(24)], zoomOut: [.key(27)],
        rotateClockwise: [.key(30)], rotateCounterclockwise: [.key(33)])))
}
