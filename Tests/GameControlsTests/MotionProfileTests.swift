import Foundation
import Testing

@testable import GameControls

@Suite("Motion profiles")
struct MotionProfileTests {
  private func profile(_ kinds: ControlKind...) -> ControlProfile {
    ControlProfile(
      name: "Steering",
      controls: kinds.enumerated().map { Control(id: String($0.offset), label: "", kind: $0.element) })
  }

  @Test func keepsEveryMotionSetting() throws {
    let tilt = TiltControl(
      left: [.key(0)], right: [.key(2)], forward: [.key(126)], back: [.key(125)],
      mouse: [.key(48)], maxAngle: 42, responseTime: 0.3, returnsToRest: false)
    let shake = ShakeControl(bindings: [.key(49)], strength: 21, duration: 0.35)
    let original = profile(.tilt(tilt), .shake(shake))
    let data = try original.fileData()
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"tilt\""))
    #expect(text.contains("\"shake\""))
    #expect(try ControlProfile.load(from: data) == original)
  }

  @Test func keepsOldControlsWhenAddingMotion() throws {
    let file = """
      {"version":1,"name":"Old","controls":[{"type":"tap","id":"a","label":"Tap",
        "at":{"x":0.5,"y":0.5},"bindings":[{"key":49}]}]}
      """
    var old = try ControlProfile.load(from: Data(file.utf8))
    #expect(old.version == ControlProfile.currentVersion)
    #expect(old.controls.first?.bindings(for: .main) == [.key(49)])
    old.controls += ControlPresets.tiltSteering.profile.controls
    #expect(try ControlProfile.load(from: old.fileData()) == old)
  }

  @Test func validatesMotionBeforeSaving() throws {
    for kind in [
      ControlKind.tilt(TiltControl(maxAngle: .nan)), .tilt(TiltControl(maxAngle: 91)),
      .tilt(TiltControl(responseTime: 0.09)), .tilt(TiltControl(responseTime: 2.1)),
      .tilt(TiltControl(mouse: [.scroll(.up)])), .tilt(TiltControl(left: [.scroll(.down)])),
      .shake(ShakeControl(bindings: [], strength: 0)),
      .shake(ShakeControl(bindings: [], strength: 30)),
      .shake(ShakeControl(bindings: [], duration: 0.09)),
      .shake(ShakeControl(bindings: [], duration: 5.1)),
    ] {
      #expect(throws: ProfileError.self) { try profile(kind).fileData() }
    }
    #expect(throws: ProfileError.self) {
      try profile(.tilt(TiltControl()), .tilt(TiltControl())).validate()
    }
    try profile(
      .tilt(TiltControl(maxAngle: 1, responseTime: 0.1)),
      .shake(ShakeControl(bindings: [], strength: 29, duration: 5))).validate()
    try profile(
      .tilt(TiltControl(maxAngle: 90, responseTime: 2)),
      .shake(ShakeControl(bindings: [], strength: 0.1, duration: 0.1))).validate()
  }
}
