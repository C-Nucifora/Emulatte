#if os(macOS)
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Oldest accepted Android")
  struct ReleaseFloorsTests {
    private func read(_ sequence: Any?, _ index: Any?, isRelease: Bool = true) throws -> ReleaseFloors? {
      var info: [String: Any] = [:]
      info[ReleaseFloors.sequenceKey] = sequence
      info[ReleaseFloors.rollbackKey] = index
      // A round trip gives the types that a real Info.plist has.
      let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
      return try ReleaseFloors.read(try #require(plist as? [String: Any]), isRelease: isRelease)
    }

    @Test func readsBothNumbers() throws {
      let floors = ReleaseFloors(imageSequence: 12, rollbackIndex: 1_796_428_801)
      #expect(try read(12, 1_796_428_801) == floors)
      #expect(try read(12, 1_796_428_801, isRelease: false) == floors)
      #expect(try read(1, 1 << 53)?.rollbackIndex == 1 << 53)
    }

    @Test func onlyADevelopmentBuildMayLackBoth() throws {
      #expect(try read(nil, nil, isRelease: false) == nil)
      let error = #expect(throws: PlayerError.self) { try read(nil, nil) }
      #expect(error?.message.contains("Reinstall") == true)
      for release in [false, true] {
        #expect(throws: PlayerError.self) { try read(12, nil, isRelease: release) }
        #expect(throws: PlayerError.self) { try read(nil, 12, isRelease: release) }
      }
    }

    @Test func refusesAnythingButAWholeNumber() {
      for value in ["12", true, 1.5, 0, -1, (1 << 53) + 1, [12], Data([12])] as [Any] {
        #expect(throws: PlayerError.self, "\(value)") { try read(value, 12, isRelease: false) }
        #expect(throws: PlayerError.self, "\(value)") { try read(12, value, isRelease: false) }
      }
    }
  }
#endif
