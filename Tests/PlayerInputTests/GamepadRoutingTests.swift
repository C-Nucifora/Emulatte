import EngineClient
import Testing

@testable import PlayerInput

@MainActor
struct GamepadRoutingTests {
  @Test func eachHeldButtonAndDirectionWaitsForItsOwnRelease() {
    var guest: [GamepadReport] = []
    let routing = GamepadRouting(
      mappedTriggerRelease: nil, redirect: { _ in false }, post: { guest.append($0) })
    var pad = GamepadReport()
    pad.buttons = [.a, .leftStick]
    pad.hatX = -1
    pad.hatY = 1
    pad.leftTrigger = 0.8
    pad.rightTrigger = 1
    pad.leftX = 0.5
    routing.select(pad)
    var expected = GamepadReport()
    expected.leftX = 0.5
    #expect(guest == [GamepadReport(), expected])

    pad.buttons = [.leftStick, .b]
    pad.hatX = 1
    pad.leftTrigger = 0
    pad.rightTrigger = 0.1
    pad.rightY = -0.25
    routing.send(pad)
    expected.buttons = [.b]
    expected.hatX = 1
    expected.rightY = -0.25
    #expect(guest.last == expected)

    pad.buttons.insert(.a)
    pad.leftTrigger = 0.1
    routing.send(pad)
    expected.buttons.insert(.a)
    expected.leftTrigger = 0.1
    #expect(guest.last == expected)
    routing.send(GamepadReport())
    #expect(guest.last == GamepadReport())
  }

  @Test(arguments: [true, false])
  func mappedSticksWaitForTheirOwnMovement(reset: Bool) {
    var mapped = GamepadReport()
    let routing = GamepadRouting(
      mappedTriggerRelease: 0.3,
      redirect: {
        mapped = $0
        return true
      }, post: { #expect($0 == GamepadReport()) })
    var pad = GamepadReport()
    pad.leftX = 1
    pad.rightY = -0.5
    if reset {
      routing.reset(holding: pad, mappedTriggerRelease: 0.3)
    } else {
      routing.select(pad)
    }
    #expect(mapped == GamepadReport())

    pad.buttons = [.a]
    routing.send(pad)
    #expect(mapped.buttons == [.a])
    #expect(mapped.leftX == 0 && mapped.rightY == 0)

    pad.leftY = 0.5
    routing.send(pad)
    #expect(mapped.leftX == 1 && mapped.leftY == 0.5 && mapped.rightY == 0)
    pad.leftY = 0
    pad.rightX = 0.5
    routing.send(pad)
    #expect(mapped == pad)
  }

  @Test(arguments: [true, false], [Float(0.75), -0.75])
  func heldSticksWaitForAMovementAndroidCanSee(reset: Bool, position: Float) {
    var mapped = GamepadReport()
    let routing = GamepadRouting(
      mappedTriggerRelease: 0.3,
      redirect: {
        mapped = $0
        return true
      }, post: { #expect($0 == GamepadReport()) })
    var pad = GamepadReport()
    pad.leftX = position
    pad.rightY = -position
    if reset {
      routing.reset(holding: pad, mappedTriggerRelease: 0.3)
    } else {
      routing.select(pad)
    }

    pad.leftX = position.nextUp
    pad.rightY = (-position).nextDown
    routing.send(pad)
    #expect(mapped == GamepadReport())

    pad.leftX += 1 / 32768
    routing.send(pad)
    #expect(mapped.leftX == pad.leftX && mapped.rightY == 0)
    // After handover, mapped sticks keep their full precision.
    pad.leftX = pad.leftX.nextUp
    pad.rightY -= 1 / 32768
    routing.send(pad)
    #expect(mapped == pad)
  }

  @Test func exactCenterReleasesEvenAQuietStick() {
    var mapped = GamepadReport()
    let routing = GamepadRouting(
      mappedTriggerRelease: 0.3,
      redirect: {
        mapped = $0
        return true
      }, post: { #expect($0 == GamepadReport()) })
    var pad = GamepadReport()
    pad.leftY = 1 / 131072
    pad.rightX = -pad.leftY
    routing.select(pad)
    #expect(mapped == GamepadReport())
    routing.send(GamepadReport())
    routing.send(pad)
    #expect(mapped == pad)
  }

  @Test func rawTriggersRearmWhenTheGuestWouldSeeARelease() {
    var guest: [GamepadReport] = []
    let routing = GamepadRouting(
      mappedTriggerRelease: nil, redirect: { _ in false }, post: { guest.append($0) })
    var pressed = GamepadReport()
    pressed.leftTrigger = 1
    pressed.rightTrigger = 1

    func releaseAndPressAgain() {
      var pad = pressed
      pad.leftTrigger = 0.5 / 1023
      pad.rightTrigger = 1 / 4096
      routing.send(pad)
      routing.send(pressed)
      #expect(guest.last?.leftTrigger == 0)
      #expect(guest.last?.rightTrigger == 1)

      pad.leftTrigger = pad.leftTrigger.nextDown
      pad.rightTrigger = 1
      routing.send(pad)
      routing.send(pressed)
      #expect(guest.last == pressed)
    }

    routing.select(pressed)
    releaseAndPressAgain()
    routing.reset(holding: pressed, mappedTriggerRelease: 0.3)
    routing.reset(holding: pressed, mappedTriggerRelease: nil)
    releaseAndPressAgain()
    routing.send(GamepadReport())
    routing.select(pressed)
    releaseAndPressAgain()
  }

  @Test func aPressDuringEditingMustEndBeforeTheMappingCanUseIt() {
    var reports: [GamepadReport] = []
    let routing = GamepadRouting(
      mappedTriggerRelease: 0.3,
      redirect: {
        reports.append($0)
        return true
      }, post: { #expect($0 == GamepadReport()) })
    var pad = GamepadReport()
    routing.select(pad)
    pad.buttons = [.a]
    pad.rightTrigger = 1
    routing.reset(holding: pad, mappedTriggerRelease: 0.3)
    pad.rightTrigger = 0.3
    routing.send(pad)
    pad.rightTrigger = 1
    routing.send(pad)
    #expect(reports.last == GamepadReport())

    pad.rightTrigger = Float(0.3).nextDown
    routing.send(pad)
    pad.rightTrigger = 1
    routing.send(pad)
    #expect(reports.last?.rightTrigger == 1)
    #expect(reports.last?.buttons.isEmpty == true)
  }

  @Test func replacementControllerStartsWithItsOwnHeldButtons() {
    var reports: [GamepadReport] = []
    var guest: [GamepadReport] = []
    let routing = GamepadRouting(
      mappedTriggerRelease: nil,
      redirect: {
        reports.append($0)
        return true
      },
      post: { guest.append($0) })
    var pad = GamepadReport()
    pad.buttons = [.a]
    routing.select(pad)
    pad.buttons.insert(.b)
    routing.send(pad)
    #expect(reports.last?.buttons == [.b])
    routing.send(GamepadReport())
    #expect(reports.last == GamepadReport())

    pad.buttons = [.b]
    routing.select(pad)
    #expect(reports.last == GamepadReport())
    pad.buttons.insert(.a)
    routing.send(pad)
    #expect(reports.last?.buttons == [.a])
    #expect(guest == [GamepadReport()])
  }
}
