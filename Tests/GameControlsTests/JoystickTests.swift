import Testing

@testable import GameControls

@Suite("Virtual joystick")
struct JoystickTests {
  @Test func touchStartsAtTheCenterAndTravelsToTheEdge() throws {
    var rig = try Rig([joystick()])
    let start = rig.send(.keyDown(Keys.w), at: 0)
    #expect(start.events == [.down(200, 250)])
    #expect(rig.engine.needsTicks)
    let half = rig.tick(0.05)
    let edge = rig.tick(0.1)
    let held = rig.run(seconds: 1)
    #expect(half.events == [.move(200, 200)])
    #expect(edge.events == [.move(200, 150)])
    #expect(held.isEmpty)
    #expect(!rig.engine.needsTicks)
    let release = rig.send(.keyUp(Keys.w))
    #expect(release.events == [.up(200, 150)])
  }

  @Test func travelIsSmoothAtTheTickRate() throws {
    var rig = try Rig([joystick()])
    rig.send(.keyDown(Keys.d), at: 0)
    let moves = rig.run(seconds: 0.2)
    var previous = 200.0
    for move in moves {
      let step = move.x - previous
      #expect(step > 0 && step <= 100.0 / 6 + 0.001)
      previous = move.x
    }
    #expect(moves.count >= 6)
    #expect(moves.events.last == .move(300, 250))
  }

  @Test(
    arguments: [
      ([Keys.w], 200.0, 150.0), ([Keys.s], 200.0, 350.0),
      ([Keys.a], 100.0, 250.0), ([Keys.d], 300.0, 250.0),
      ([Keys.w, Keys.d], 270.71, 179.29), ([Keys.s, Keys.a], 129.29, 320.71),
    ])
  func keysPointTheStick(keys: [UInt16], x: Double, y: Double) throws {
    var rig = try Rig([joystick(travelTime: 0)])
    for key in keys { rig.send(.keyDown(key)) }
    let fingers = rig.fingers.values.map { Event(.move, $0.x, $0.y) }
    #expect(fingers == [.move(x, y)])
    for key in keys { rig.send(.keyUp(key)) }
    #expect(rig.fingers.isEmpty)
  }

  @Test func oppositeKeysReturnToTheCenterWithoutLifting() throws {
    var rig = try Rig([joystick(travelTime: 0)])
    rig.send(.keyDown(Keys.w))
    let both = rig.send(.keyDown(Keys.s))
    let one = rig.send(.keyUp(Keys.w))
    #expect(both.events == [.move(200, 250)])
    #expect(one.events == [.move(200, 350)])
  }

  @Test func changingDirectionKeepsTheSameFinger() throws {
    var rig = try Rig([joystick()])
    rig.send(.keyDown(Keys.w), at: 0)
    rig.run(seconds: 0.2)
    rig.send(.keyDown(Keys.d))
    let turning = rig.run(seconds: 0.2)
    rig.send(.keyUp(Keys.w))
    let straightening = rig.run(seconds: 0.2)
    #expect(turning.phases.allSatisfy { $0 == .move })
    #expect(turning.events.last == .move(270.71, 179.29))
    #expect(straightening.phases.allSatisfy { $0 == .move })
    #expect(straightening.events.last == .move(300, 250))
  }

  @Test func controllerStickDrivesTheSameJoystick() throws {
    var rig = try Rig([joystick()])
    let start = rig.send(.controller(ControllerState(leftY: -1)), at: 0)
    let edge = rig.tick(0.1)
    let rest = rig.send(.controller(ControllerState(leftY: -0.1)))
    #expect(start.events == [.down(200, 250)])
    #expect(edge.events == [.move(200, 150)])
    #expect(rest.events == [.up(200, 150)])
    #expect(!rig.engine.needsTicks)
  }

  @Test func stickIsAnalogAndTheDeadZoneIsRemoved() throws {
    var rig = try Rig([joystick(travelTime: 0)])
    // Halfway between the dead zone of 0.15 and full travel.
    let half = rig.send(.controller(ControllerState(leftX: 0.575)))
    let past = rig.send(.controller(ControllerState(leftX: 3)))
    #expect(half.events == [.down(200, 250), .move(250, 250)])
    #expect(past.events == [.move(300, 250)])
  }

  @Test func heldKeysWinOverTheStick() throws {
    var rig = try Rig([joystick(travelTime: 0)])
    rig.send(.controller(ControllerState(leftX: 1)))
    let keys = rig.send(.keyDown(Keys.w))
    let stickAgain = rig.send(.keyUp(Keys.w))
    #expect(keys.events == [.move(200, 150)])
    #expect(stickAgain.events == [.move(300, 250)])
  }

  @Test func otherStickIsIgnored() throws {
    var rig = try Rig([joystick()])
    let updates = rig.send(.controller(ControllerState(rightX: 1)))
    #expect(updates.isEmpty)
  }

  @Test func stickInTheCornerKeepsItsFullTravel() throws {
    var corner = JoystickControl(
      center: point(0, 0), radius: 0.2, up: [.key(Keys.w)], down: [], left: [], right: [])
    corner.travelTime = 0
    var rig = try Rig([Control(id: "c", label: "c", kind: .joystick(corner))])
    let down = rig.send(.keyDown(Keys.w))
    #expect(down.events == [.down(100, 100), .move(100, 0)])
    #expect(!rig.engine.needsTicks)
  }
}
