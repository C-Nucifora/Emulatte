import Foundation
import Testing

@testable import GameControls

struct LegacyBoundsTests {
  @Test(arguments: ["[", #"{"a":"#])
  func deepJSON(_ opening: String) throws {
    let data = Data(String(repeating: opening, count: 513).utf8)
    #expect(throws: ProfileError.self) { try ControlProfile.load(from: data) }
    #expect(throws: ProfileError.self) { try ControlProfile(name: "Game", legacyData: data) }
  }

  @Test func legacyLayoutLimits() throws {
    let entry = LegacyTouchBinding(keyCode: 1, label: "A", x: 0, y: 1)
    func layout(_ count: Int) throws -> Data {
      try JSONEncoder().encode(Array(repeating: entry, count: count))
    }
    var data = try layout(1_024)
    data.append(Data(repeating: 32, count: (4 << 20) - data.count))
    let profile = try ControlProfile(name: "Game", legacyData: data)
    #expect(profile.controls.count == 1_024)
    data.append(32)
    #expect(throws: ProfileError.self) { try ControlProfile(name: "Game", legacyData: data) }
    #expect(throws: ProfileError.self) { try ControlProfile(name: "Game", legacyData: layout(1_025)) }
  }
}
