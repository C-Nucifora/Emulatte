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

  @Test func importedProfilesAcceptOnlyOneLeadingUTF8Mark() throws {
    let profile = ControlProfile(name: "Game")
    let data = try profile.fileData()
    let mark = Data([0xef, 0xbb, 0xbf])
    #expect(try ControlProfile.load(from: mark + data).name == "Game")
    let text = String(decoding: data, as: UTF8.self)
    for invalid in [mark + mark + data, text.data(using: .utf16)!, text.data(using: .utf32)!,
                    Data(#"{"version":1,}"#.utf8)] {
      #expect(throws: ProfileError.unreadable("The data is incomplete or has a formatting error.")) {
        try ControlProfile.load(from: invalid)
      }
    }
    #expect(throws: ProfileError.self) { try ControlProfile(name: "Game", legacyData: mark + Data("[]".utf8)) }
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
