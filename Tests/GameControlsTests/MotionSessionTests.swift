import Foundation
import Testing

@testable import GameControls

@MainActor
private final class MotionRecorder: ControlsSink, MotionSink {
  var readings: [MotionReading] = []
  var resets = 0

  func setMotion(_ reading: MotionReading?) {
    if let reading { readings.append(reading) } else { resets += 1 }
  }

  func touchDown(contact id: Int, x: Double, y: Double) { Issue.record("Unexpected touch") }
  func touchMove(contact id: Int, x: Double, y: Double) { Issue.record("Unexpected move") }
  func touchUp(contact id: Int, x: Double, y: Double) { Issue.record("Unexpected lift") }
  func touchesDidChange() { Issue.record("Unexpected contacts") }
}

@MainActor
@Suite("Motion session")
struct MotionSessionTests {
  private let sink = MotionRecorder()

  private func session(_ profile: ControlProfile = ControlPresets.tiltSteering.profile) throws
    -> ControlsSession
  {
    let result = try ControlsSession(profile: profile, width: 720, height: 1280, sink: sink)
    result.motionSink = sink
    return result
  }

  @Test(arguments: [Keys.a, Keys.d, 123, 124, 125, 126])
  func presetSteersAndReturns(key: UInt16) throws {
    let controls = try session()
    #expect(controls.handle(ControlsKeyEvent(code: key, isDown: true, time: 0)))
    controls.tick(at: 0.2)
    let reading = try #require(sink.readings.last)
    switch key {
    case Keys.a, 123: #expect(reading.acceleration.x > 4)
    case Keys.d, 124: #expect(reading.acceleration.x < -4)
    case 126: #expect(reading.acceleration.z > 4)
    default: #expect(reading.acceleration.z < -4)
    }
    #expect(!controls.needsTicks)
    #expect(controls.handle(ControlsKeyEvent(code: key, isDown: false, time: 0.3)))
    controls.tick(at: 0.4)
    #expect(controls.needsTicks)
    #expect(sink.resets == 0)
    controls.tick(at: 0.5)
    #expect(sink.resets == 1)
    #expect(!controls.needsTicks)
  }

  @Test(arguments: ["disable", "focus", "load", "close", "resize"])
  func exitsCancelTiltAndShake(exit: String) throws {
    let controls = try session()
    _ = controls.handle(ControlsKeyEvent(code: Keys.a, isDown: true, time: 0))
    controls.tick(at: 0.25)
    controls.shake(at: 0.3)
    controls.tick(at: 0.34)
    #expect(controls.needsTicks)
    let count = sink.readings.count
    switch exit {
    case "disable": controls.setEnabled(false)
    case "focus": controls.focusLost()
    case "load": try controls.load(ControlProfile(name: "New"))
    case "close": controls.close()
    default: controls.setDisplaySize(width: 0, height: 0)
    }
    #expect(sink.resets == 1)
    #expect(!controls.needsTicks)
    #expect(controls.heldKeys.isEmpty)
    controls.tick(at: 1)
    controls.focusLost()
    #expect(sink.readings.count == count)
    #expect(sink.resets == 1)
  }

  /// The window stops its event monitor for an empty profile, which closes the
  /// session, and starts it again later. The sink has to be set again then.
  @Test func aClosedSessionDrivesMotionAgainOnceItHasASink() throws {
    let controls = try session(ControlProfile(name: "Empty"))
    controls.close()
    controls.shake(at: 1)
    controls.tick(at: 1.1)
    #expect(sink.readings.isEmpty && sink.resets == 0)
    controls.focusLost()

    controls.motionSink = sink
    controls.shake(at: 2)
    controls.tick(at: 2.1)
    let moving = try #require(sink.readings.last)
    #expect(abs(moving.acceleration.x) > 1)
    controls.tick(at: 3)
    #expect(sink.resets == 1)
    #expect(!controls.needsTicks)
  }

  @Test(arguments: [[Keys.a, Keys.d], [Keys.d, Keys.a]])
  func missedReleasesOfOpposingKeysKeepSteeringCentred(_ keys: [UInt16]) throws {
    let body = TiltControl(left: [.key(Keys.a)], right: [.key(Keys.d)], returnsToRest: false)
    let tilt = Control(id: "t", label: "Tilt", kind: .tilt(body))
    let controls = try session(ControlProfile(name: "", controls: [tilt]))
    var order = KeyOrder()
    for (index, code) in keys.enumerated() {
      let event = ControlsKeyEvent(code: code, isDown: true, time: Double(index) * 0.01)
      let used = order.route(event, to: controls, typing: .off)
      #expect(used)
    }
    controls.tick(at: 0.25)
    sink.readings = []

    let missed = KeyOrder.missedReleases(of: order.usedKeys, isSecureInputOn: false) { _ in false }
    order.releaseMissedKeys(missed, in: controls, at: 0.3)
    controls.tick(at: 0.55)
    controls.tick(at: 30)
    #expect(sink.readings.isEmpty)
    #expect(order.usedKeys.isEmpty)
    #expect(controls.heldKeys.isEmpty)
    #expect(!controls.needsTicks)
  }

  @Test func releasingBothDirectionsKeepsTheLastTiltWhenReturnIsOff() throws {
    let body = TiltControl(
      left: [.trigger(.left)], forward: [.controller(.dpadUp)], returnsToRest: false)
    let tilt = Control(id: "t", label: "Tilt", kind: .tilt(body))
    let controls = try session(ControlProfile(name: "", controls: [tilt]))
    _ = controls.handle(ControllerState(buttons: [.dpadUp], leftTrigger: 1), at: 0)
    controls.tick(at: 0.25)
    let diagonal = try #require(sink.readings.last)
    #expect(diagonal.acceleration.x > 0 && diagonal.acceleration.z > 0)

    _ = controls.handle(ControllerState(), at: 0.3)
    controls.tick(at: 0.55)
    #expect(sink.resets == 0)
    #expect(sink.readings.last == diagonal)
  }

  @Test func mouseOnlySteersWhileHeldAndCanLeaveThePhoneTilted() throws {
    let body = TiltControl(mouse: [.key(Keys.space)], returnsToRest: false)
    let control = Control(id: "t", label: "Tilt", kind: .tilt(body))
    let controls = try session(ControlProfile(name: "", controls: [control]))
    let move = ControlsPointerEvent(.moved(dx: 200, dy: 0), time: 0.01)
    #expect(!controls.handle(move))
    _ = controls.handle(ControlsKeyEvent(code: Keys.space, isDown: true, time: 0.02))
    #expect(controls.isPointerCaptured)
    #expect(controls.handle(ControlsPointerEvent(.moved(dx: 200, dy: 0), time: 0.03)))
    controls.tick(at: 0.25)
    _ = controls.handle(ControlsKeyEvent(code: Keys.space, isDown: false, time: 0.3))
    #expect(!controls.isPointerCaptured)
    #expect(!controls.needsTicks)
    #expect(sink.resets == 0)
    let held = try #require(sink.readings.last)
    #expect(held.acceleration.x < -4)
    controls.focusLost()
    #expect(sink.resets == 1)
  }

  @Test func shakePlaysOncePerPressAndAlsoWorksWithoutABinding() throws {
    let body = ShakeControl(bindings: [.key(Keys.space)], duration: 0.3)
    let control = Control(id: "s", label: "Shake", kind: .shake(body))
    let controls = try session(ControlProfile(name: "", controls: [control]))
    _ = controls.handle(ControlsKeyEvent(code: Keys.space, isDown: true, time: 0))
    controls.tick(at: 0.1)
    let moving = try #require(sink.readings.last)
    #expect(abs(moving.acceleration.x) > 1)
    _ = controls.handle(ControlsKeyEvent(code: Keys.space, isDown: true, isRepeat: true, time: 0.2))
    controls.tick(at: 0.31)
    #expect(sink.resets == 1)
    try controls.load(ControlProfile(name: "Empty"))
    controls.shake(at: 1)
    #expect(controls.needsTicks)
    controls.tick(at: 1.5)
    #expect(sink.resets == 2)
    #expect(!controls.needsTicks)
  }

  @Test func aMenuShakeWaitsForDefaultModeAndChecksFocusAgain() throws {
    let controls = try session(ControlProfile(name: "Empty"))
    let tracking = RunLoop.Mode("MenuTracking")
    // On Linux the main actor can run on a worker thread.
    let loop = RunLoop.current
    // A mode without an input source can return without running its blocks.
    let timer = Timer(fire: .distantFuture, interval: 0, repeats: false) { _ in }
    defer { timer.invalidate() }
    loop.add(timer, forMode: tracking)
    loop.add(timer, forMode: .default)
    controls.shakeAfterMenuTracking(on: loop) { true }
    #expect(!controls.needsTicks)
    _ = loop.run(mode: tracking, before: Date())
    #expect(!controls.needsTicks)
    _ = loop.run(mode: .default, before: Date())
    #expect(controls.needsTicks)
    controls.focusLost()
    controls.shakeAfterMenuTracking(on: loop) { false }
    _ = loop.run(mode: .default, before: Date())
    #expect(!controls.needsTicks)
  }
}
