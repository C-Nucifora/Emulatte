import Foundation
import Testing

@testable import GameControls

@Suite("Profile files")
struct ProfileFileTests {
  private var everyKind: ControlProfile {
    let button = ButtonControl(at: point(0.1, 0.2), bindings: [.key(Keys.e), .mouse(.right)])
    return ControlProfile(
      name: "Every kind",
      controls: [
        tapButton("tap", 0.5, 0.5, .key(1), .controller(.x), .trigger(.left), .scroll(.right)),
        Control(id: "toggle", label: "Run", kind: .toggle(button)),
        Control(
          id: "turbo", label: "Turbo",
          kind: .turbo(TurboControl(at: point(0, 1), bindings: [.key(2)], tapsPerSecond: 12))),
        joystick(),
        mouseLook(sensitivity: 2.5, invertY: true),
        fireButton(),
        Control(
          id: "swipe", label: "Swipe",
          kind: .swipe(
            SwipeControl(
              from: point(0.3, 0.3), angle: 45, distance: 0.25, bindings: [.scroll(.up)]))),
        pinchControl(),
        Control(
          id: "macro", label: "Combo ★",
          kind: .macro(
            MacroControl(
              bindings: [.key(3)],
              steps: [
                .tap(at: point(0.1, 0.1), duration: 0.1), .wait(duration: 0.5),
                .swipe(from: point(0, 0), to: point(1, 1), duration: 0.2),
              ]))),
      ])
  }

  private func load(_ json: String) throws(ProfileError) -> ControlProfile {
    try ControlProfile.load(from: Data(json.utf8))
  }

  @Test func everyKindSurvivesARoundTrip() throws {
    let profile = everyKind
    let data = try profile.fileData()
    let loaded = try ControlProfile.load(from: data)
    #expect(loaded == profile)
    #expect(try loaded.fileData() == data)
  }

  @Test func readsAFileWrittenByHand() throws {
    let profile = try load(
      """
      {"version": 1, "name": "Hand", "controls": [
        {"id": "a", "label": "Jump", "type": "tap",
         "at": {"x": 0.9, "y": 0.8}, "bindings": [{"key": 49}, {"controller": "a"}]}
      ]}
      """)
    #expect(
      profile.controls == [
        Control(
          id: "a", label: "Jump",
          kind: .tap(
            ButtonControl(at: point(0.9, 0.8), bindings: [.key(49), .controller(.a)])))
      ])
  }

  @Test(arguments: [0, 4, 99])
  func refusesOtherVersionsBeforeReadingTheRest(version: Int) {
    #expect(throws: ProfileError.unsupportedVersion(version)) {
      try load("{\"version\": \(version), \"controls\": \"something newer\"}")
    }
    let message = ProfileError.unsupportedVersion(version).errorDescription
    #expect(message == "This profile is version \(version). This app reads versions 1 to 3.")
  }

  @Test(
    arguments: [
      "", "not json", "[]", "{}", "{\"version\": \"1\"}",
      "{\"version\": 1, \"name\": \"n\"}",
      "{\"version\": 1, \"name\": \"n\", \"controls\": [{\"id\": \"a\"}]}",
      """
      {"version": 1, "name": "n", "controls": [
        {"id": "a", "label": "a", "type": "laser"}]}
      """,
      """
      {"version": 1, "name": "n", "controls": [{"id": "a", "label": "a", "type": "tap",
        "at": {"x": 0, "y": 0}, "bindings": [{"key": 1, "mouse": "left"}]}]}
      """,
      """
      {"version": 1, "name": "n", "controls": [{"id": "a", "label": "a", "type": "tap",
        "at": {"x": 0, "y": 0}, "bindings": [{"key": 70000}]}]}
      """,
    ])
  func refusesUnreadableFiles(json: String) {
    do {
      _ = try load(json)
      Issue.record("loaded \(json)")
    } catch {
      let failure: any Error = error
      guard case .unreadable(let reason)? = failure as? ProfileError else {
        Issue.record("\(error)")
        return
      }
      #expect(!reason.isEmpty)
    }
  }

  @Test func namesTheMissingMember() {
    #expect(throws: ProfileError.unreadable("controls is missing")) {
      try load("{\"version\": 1, \"name\": \"n\"}")
    }
  }

  @Test func refusesOutOfRangeValuesInAFile() {
    let json = """
      {"version": 1, "name": "n", "controls": [{"id": "a", "label": "a", "type": "tap",
        "at": {"x": 1.5, "y": 0}, "bindings": []}]}
      """
    #expect(throws: ProfileError.invalid("a has at.x 1.5, outside 0.0 to 1.0")) {
      try load(json)
    }
  }

  private static func outOfRange() -> [Control] {
    let spot = point(0.5, 0.5)
    let region = ControlRegion(x: 0.5, y: 0, width: 0.5, height: 1)
    func look(_ change: (inout MouseLookControl) -> Void) -> Control {
      var body = MouseLookControl(region: region, toggle: [])
      change(&body)
      return Control(id: "c", label: "c", kind: .mouseLook(body))
    }
    func stick(_ change: (inout JoystickControl) -> Void) -> Control {
      var body = JoystickControl(
        center: spot, radius: 0.1, up: [], down: [], left: [], right: [])
      change(&body)
      return Control(id: "c", label: "c", kind: .joystick(body))
    }
    func swipe(angle: Double = 0, distance: Double = 0.2, duration: Double = 0.1) -> Control {
      Control(
        id: "c", label: "c",
        kind: .swipe(
          SwipeControl(
            from: spot, angle: angle, distance: distance, duration: duration, bindings: [])))
    }
    func pinch(_ change: (inout PinchRotateControl) -> Void) -> Control {
      var body = PinchRotateControl(center: spot, radius: 0.2)
      change(&body)
      return Control(id: "c", label: "c", kind: .pinchRotate(body))
    }
    func macro(_ steps: [MacroStep]) -> Control {
      Control(id: "c", label: "c", kind: .macro(MacroControl(bindings: [], steps: steps)))
    }
    func turbo(_ rate: Double) -> Control {
      Control(
        id: "c", label: "c",
        kind: .turbo(TurboControl(at: spot, bindings: [], tapsPerSecond: rate)))
    }
    return [
      tapButton("c", -0.1, 0.5), tapButton("c", 0.5, 1.1), tapButton("c", .nan, 0.5),
      tapButton("c", 0.5, .infinity), tapButton("", 0.5, 0.5),
      turbo(0), turbo(31), turbo(.nan),
      stick { $0.radius = 0 }, stick { $0.radius = 0.6 }, stick { $0.deadZone = 1 },
      stick { $0.travelTime = -1 }, stick { $0.center = point(2, 0) },
      stick { $0.up = [.scroll(.up)] },
      look { $0.region.width = 0 }, look { $0.region.x = 0.8 }, look { $0.region.height = 1.2 },
      look { $0.sensitivity = 0 }, look { $0.sensitivity = 100 }, look { $0.stickSpeed = 0 },
      look { $0.deadZone = -0.1 },
      swipe(angle: 400), swipe(distance: 0), swipe(duration: 0), swipe(duration: 6),
      pinch { $0.radius = 0.9 }, pinch { $0.zoomSpeed = 0 }, pinch { $0.rotationSpeed = 1000 },
      pinch { $0.zoomIn = [.scroll(.down)] },
      macro([]), macro([.wait(duration: -1)]), macro([.tap(at: spot, duration: 0)]),
      macro([.tap(at: point(3, 0), duration: 1)]),
      macro([.swipe(from: spot, to: point(0, -1), duration: 1)]),
    ]
  }

  @Test(arguments: 0..<34)
  func refusesOutOfRangeValues(index: Int) {
    let cases = Self.outOfRange()
    #expect(cases.count == 34)
    let profile = ControlProfile(name: "n", controls: [cases[index]])
    #expect(throws: ProfileError.self) { try profile.validate() }
    #expect(throws: ProfileError.self) { try profile.fileData() }
  }

  /// A file like this would hold up the window that loads it, and the editor.
  @Test func refusesMoreThanAnyoneNeeds() throws {
    func tap(_ index: Int) -> Control { tapButton("c\(index)", 0.5, 0.5, .key(1)) }
    func macro(_ steps: Int) -> ControlProfile {
      let body = MacroControl(
        bindings: [.key(3)], steps: Array(repeating: .wait(duration: 0.1), count: steps))
      return ControlProfile(name: "n", controls: [Control(id: "m", label: "M", kind: .macro(body))])
    }
    func labelled(_ length: Int) -> ControlProfile {
      var control = tap(0)
      control.label = String(repeating: "x", count: length)
      return ControlProfile(name: "n", controls: [control])
    }
    func bound(_ count: Int) -> ControlProfile {
      let button = ButtonControl(
        at: point(0.5, 0.5), bindings: Array(repeating: .key(1), count: count))
      return ControlProfile(name: "n", controls: [Control(id: "b", label: "B", kind: .tap(button))])
    }
    func controls(_ count: Int) -> ControlProfile {
      ControlProfile(name: "n", controls: (0..<count).map(tap))
    }
    let cases: [((Int) -> ControlProfile, Int)] = [
      (controls, ControlLimits.controls), (macro, ControlLimits.macroSteps),
      (labelled, ControlLimits.textLength), (bound, ControlLimits.bindings),
    ]
    for (make, limit) in cases {
      let data = try make(limit).fileData()
      #expect(try ControlProfile.load(from: data) == make(limit))
      #expect(throws: ProfileError.self) { try make(limit + 1).validate() }
    }
    let huge = ControlProfile(name: String(repeating: "x", count: ControlLimits.fileBytes))
    #expect(throws: ProfileError.tooLarge) { try huge.fileData() }
    let padded = Data(repeating: 0x20, count: ControlLimits.fileBytes + 1)
    #expect(throws: ProfileError.tooLarge) { try ControlProfile.load(from: padded) }
  }

  @Test func refusesClashingControls() {
    let twice = ControlProfile(
      name: "n", controls: [tapButton("a", 0, 0), tapButton("a", 1, 1)])
    #expect(throws: ProfileError.invalid("two controls have the id a")) { try twice.validate() }
    var second = mouseLook()
    second.id = "other"
    let looks = ControlProfile(name: "n", controls: [mouseLook(), second])
    #expect(throws: ProfileError.invalid("only one mouse-look control is allowed")) {
      try looks.validate()
    }
  }

  @Test func saysWhetherItUsesAController() {
    func uses(_ control: Control) -> Bool {
      ControlProfile(name: "n", controls: [control]).usesController
    }
    #expect(uses(joystick()))
    #expect(!uses(joystick(stick: nil)))
    #expect(uses(mouseLook()))
    #expect(uses(tapButton("a", 0, 0, .controller(.a))))
    #expect(uses(tapButton("a", 0, 0, .trigger(.left))))
    #expect(!uses(tapButton("a", 0, 0, .key(1))))
  }
}

@Suite("Macro profile versions")
struct MacroProfileTests {
  private func file(_ version: Int, fields: String = "") -> Data {
    Data("""
      {"version":\(version),"name":"Game","controls":[
        {"id":"a","label":"Tap","type":"macro","bindings":[{"key":49}],
         "steps":[{"type":"tap","at":{"x":0.5,"y":0.5},"duration":0.12}]\(fields)}]}
      """.utf8)
  }

  @Test(arguments: [1, 2])
  func oldMacrosStillRunOnceAtRecordedSpeed(_ version: Int) throws {
    let profile = try ControlProfile.load(from: file(version))
    var rig = try Rig(profile.controls)
    #expect(rig.send(.keyDown(49), at: 0).phases == [.down])
    #expect(rig.tick(0.119).isEmpty)
    #expect(rig.tick(0.12).phases == [.up])
    #expect(!rig.engine.needsTicks)
    let saved = String(decoding: try profile.fileData(), as: UTF8.self)
    #expect(saved.contains("\"version\" : 2"))
    #expect(!saved.contains("repeatCount"))
    #expect(!saved.contains("speed"))
  }

  @Test(arguments: [1, 999], MacroSpeed.allCases)
  func savesPlaybackSettings(count: Int, speed: MacroSpeed) throws {
    let fields = ",\"speed\":\(speed.rawValue),\"repeatCount\":\(count)"
    let profile = try ControlProfile.load(from: file(3, fields: fields))
    guard case .macro(let body) = profile.controls[0].kind else {
      Issue.record("Missing macro")
      return
    }
    #expect(body.repeatCount == count)
    #expect(body.speed == speed)
    let data = try profile.fileData()
    let version = count == 1 && speed == .normal ? 2 : 3
    #expect(String(decoding: data, as: UTF8.self).contains("\"version\" : \(version)"))
    #expect(try ControlProfile.load(from: data) == profile)
  }

  @Test(arguments: [
    "\"repeatCount\":0", "\"repeatCount\":1000", "\"repeatCount\":1.5",
    "\"speed\":0.49", "\"speed\":1.5", "\"speed\":4.01", "\"speed\":null",
  ])
  func refusesInvalidSettings(_ field: String) {
    #expect(throws: ProfileError.self) { try ControlProfile.load(from: file(3, fields: "," + field)) }
  }
}
