#if canImport(PlayerInput)
  import Foundation
  import PlayerInput
  import Testing

  @testable import GameControls

  @Suite("Saved key-to-touch layouts")
  struct LegacyLayoutTests {
    private let saved = [
      TouchBinding(keyCode: 49, label: "Space", x: 0.5, y: 0.85),
      TouchBinding(keyCode: 123, label: "←", x: 0, y: 1),
      TouchBinding(keyCode: 13, label: "W", x: 1.0 / 3, y: 0),
      // A second spot on one key, which the old code never touched.
      TouchBinding(keyCode: 49, label: "Space", x: 0.1, y: 0.1),
    ]

    /// What `DisplayWindow` wrote to `UserDefaults`.
    private func stored(_ bindings: [TouchBinding]) throws -> Data {
      try JSONEncoder().encode(bindings)
    }

    @Test func nothingIsLost() throws {
      let profile = try ControlProfile(name: "Game", legacyData: stored(saved))
      let back: [TouchBinding] = profile.controls.compactMap { control in
        guard case .tap(let button) = control.kind, button.bindings.count == 1,
          case .key(let code) = button.bindings[0]
        else { return nil }
        return TouchBinding(keyCode: code, label: control.label, x: button.at.x, y: button.at.y)
      }
      #expect(back == saved)
      #expect(profile.version == ControlProfile.currentVersion)
      #expect(profile.name == "Game")
    }

    @Test func convertedProfilesAreValidFiles() throws {
      let profile = try ControlProfile(name: "Game", legacyData: stored(saved))
      #expect(try ControlProfile.load(from: profile.fileData()) == profile)
    }

    @Test func mirrorTypeHasTheSameShape() throws {
      let mirror = try JSONDecoder().decode([LegacyTouchBinding].self, from: stored(saved))
      let again = try JSONDecoder().decode(
        [TouchBinding].self, from: JSONEncoder().encode(mirror))
      #expect(again == saved)
    }

    @Test func firstSpotForAKeyStillWins() throws {
      var engine = ControlEngine()
      _ = engine.setDisplaySize(width: 1000, height: 1000)
      _ = try engine.load(ControlProfile(name: "Game", legacyData: stored(saved)))
      let down = engine.handle(.keyDown(49), at: 0).updates
      let up = engine.handle(.keyUp(49), at: 0).updates
      #expect(down.events == [.down(500, 850)])
      #expect(up.events == [.up(500, 850)])
    }

    @Test func positionsOutsideThePictureMoveToItsEdge() throws {
      let profile = try ControlProfile(
        name: "Game", legacyData: stored([TouchBinding(keyCode: 1, label: "1", x: -3, y: 7)]))
      #expect(profile.controls == [tapAt(0, 1)])
      try profile.validate()
    }

    private func tapAt(_ x: Double, _ y: Double) -> Control {
      Control(
        id: "legacy-0", label: "1",
        kind: .tap(ButtonControl(at: ControlPoint(x: x, y: y), bindings: [.key(1)])))
    }

    @Test func emptyLayoutBecomesAnEmptyProfile() throws {
      let profile = try ControlProfile(name: "Game", legacyData: stored([]))
      #expect(profile.controls.isEmpty)
    }

    @Test func damagedDataIsRefused() {
      #expect(throws: ProfileError.self) {
        try ControlProfile(name: "Game", legacyData: Data("{}".utf8))
      }
    }
  }
#endif
