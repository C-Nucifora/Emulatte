import Foundation
import Testing

@testable import GameControls

@Suite("Saved game settings")
struct ProfileConformanceTests {
  @Test(arguments: [0, 1, 2, 3])
  func supportedVersions(_ version: Int) throws {
    let file = Data(#"{"version":\#(version),"name":"Sample","controls":[]}"#.utf8)
    if version == 1 || version == 2 {
      #expect(try ControlProfile.load(from: file) == ControlProfile(name: "Sample"))
    } else {
      #expect(throws: ProfileError.unsupportedVersion(version)) {
        try ControlProfile.load(from: file)
      }
    }
  }

  @Test(arguments: ["version", "name", "controls"])
  func requiredMembers(_ name: String) throws {
    var fields: [String: Any] = ["name": "Sample", "version": 2, "controls": []]
    fields.removeValue(forKey: name)
    let file = try JSONSerialization.data(withJSONObject: fields)
    #expect(throws: ProfileError.unreadable("\(name) is missing")) {
      try ControlProfile.load(from: file)
    }
  }

  @Test(arguments: [-1, 0, 1])
  func fileSize(_ offset: Int) throws {
    var data = Data(#"{"version":2,"name":"Sample","controls":[]}"#.utf8)
    data.append(Data(repeating: 32, count: ControlLimits.fileBytes + offset - data.count))
    if offset > 0 {
      #expect(throws: ProfileError.tooLarge) { try ControlProfile.load(from: data) }
    } else {
      #expect(try ControlProfile.load(from: data).name == "Sample")
    }
  }

  @Test(arguments: [-1, 0, 1])
  func numberOfControls(_ offset: Int) throws {
    let count = ControlLimits.controls + offset
    let controls = (0..<count).map { tapButton("tap\($0)", 0, 1) }
    let profile = ControlProfile(name: "Keys", controls: controls)
    let data = try JSONEncoder().encode(profile)
    if offset > 0 {
      #expect(throws: ProfileError.invalid("more than \(ControlLimits.controls) controls")) {
        try ControlProfile.load(from: data)
      }
    } else {
      #expect(try ControlProfile.load(from: data) == profile)
    }
  }

  @Test(arguments: [-1, 0, 1])
  func labelLengthCountsCharacters(_ offset: Int) throws {
    let label = String(repeating: "👋🏽", count: ControlLimits.textLength + offset)
    var control = tapButton("tap", 0, 1)
    control.label = label
    let profile = ControlProfile(name: "Keys", controls: [control])
    let data = try JSONEncoder().encode(profile)
    if offset > 0 {
      let message = "an id or a label is longer than \(ControlLimits.textLength) characters"
      #expect(throws: ProfileError.invalid(message)) { try ControlProfile.load(from: data) }
    } else {
      #expect(try ControlProfile.load(from: data) == profile)
    }
  }

  @Test(arguments: [-1, 0, 1])
  func bindingsAndMacroSteps(_ offset: Int) throws {
    let bindings = (0..<(ControlLimits.bindings + offset)).map { InputBinding.key(UInt16($0)) }
    let tap = ButtonControl(at: point(0, 1), bindings: bindings)
    let steps = Array(repeating: MacroStep.wait(duration: 1), count: ControlLimits.macroSteps + offset)
    let macro = MacroControl(bindings: [.key(1)], steps: steps)
    let cases: [(ControlKind, String)] = [
      (.tap(tap), "more than \(ControlLimits.bindings) bindings"),
      (.macro(macro), "more than \(ControlLimits.macroSteps) steps"),
    ]
    for (kind, reason) in cases {
      let control = Control(id: "a", label: "", kind: kind)
      let profile = ControlProfile(name: "Keys", controls: [control])
      let data = try JSONEncoder().encode(profile)
      if offset > 0 {
        #expect(throws: ProfileError.invalid("a has \(reason)")) {
          try ControlProfile.load(from: data)
        }
      } else {
        #expect(try ControlProfile.load(from: data) == profile)
      }
    }
  }

  @Test(arguments: [-1, 0, 1, 65_534, 65_535, 65_536])
  func legacyKeyCode(_ code: Int) throws {
    let bytes = Data(#"[{"keyCode":\#(code),"label":"","x":0,"y":1}]"#.utf8)
    if let key = UInt16(exactly: code) {
      let profile = try ControlProfile(name: "Legacy", legacyData: bytes)
      #expect(profile.controls.first?.allBindings == [.key(key)])
    } else {
      #expect(throws: ProfileError.self) { try ControlProfile(name: "Legacy", legacyData: bytes) }
    }
  }
}
