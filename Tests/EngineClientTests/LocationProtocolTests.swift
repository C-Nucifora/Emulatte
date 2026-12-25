import Testing

@testable import EngineClient

@Suite("Engine location wire format")
struct LocationProtocolTests {
  @Test func sendsEveryFieldInTheEnginesOrder() throws {
    let fix = LocationFix(
      latitude: -27.4975, longitude: 153.0137, altitude: 12.5, accuracy: 8, speed: 1.5,
      bearing: 270)
    #expect(
      try EngineCommand.location(fix).encoded()
        == "location -27.4975 153.0137 12.5 8.0 1.5 270.0")
  }

  @Test func fillsUnsetFieldsWithTheEnginesDefaults() throws {
    let fix = LocationFix(latitude: 0, longitude: -180)
    #expect(try EngineCommand.location(fix).encoded() == "location 0.0 -180.0 0.0 10.0 0.0 0.0")
  }

  @Test func encodesOff() throws {
    #expect(try EngineCommand.locationOff.encoded() == "location off")
  }

  @Test func acceptsTheNorthPoleAtTheDateLine() throws {
    let fix = LocationFix(latitude: 90, longitude: 180)
    #expect(try fix.encoded() == "location 90.0 180.0 0.0 10.0 0.0 0.0")
  }

  @Test func refusesValuesTheEngineWouldRejectOrCannotPassOn() {
    for fix in [
      LocationFix(latitude: 90.1, longitude: 0),
      LocationFix(latitude: -90.1, longitude: 0),
      LocationFix(latitude: 0, longitude: -180.1),
      LocationFix(latitude: 0, longitude: 181),
      LocationFix(latitude: .nan, longitude: 0),
      LocationFix(latitude: 0, longitude: 0, altitude: .infinity),
      LocationFix(latitude: 0, longitude: 0, accuracy: .nan),
    ] {
      #expect(throws: EngineError.invalidCommand("the location is out of range")) {
        try EngineCommand.location(fix).encoded()
      }
    }
  }
}
