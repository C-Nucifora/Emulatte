import Testing

@testable import EngineClient

@Suite("Engine motion wire format")
struct MotionProtocolTests {
  @Test func sendsNineValuesInSensorAndAxisOrder() throws {
    let command = EngineCommand.motion(
      acceleration: SIMD3(0.5, -9.7, 0.001), gyroscope: SIMD3(0.25, 0, -20),
      magnetic: SIMD3(22, -5.5, -42))
    // The engine applies the sensor ranges after parsing.
    #expect(try command.encoded() == "motion 0.5 -9.7 0.001 0.25 0.0 -20.0 22.0 -5.5 -42.0")
    #expect(try EngineCommand.motionOff.encoded() == "motion off")
  }

  @Test func rejectsValuesThatAreNotFiniteAsFloats() {
    for bad in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
      let command = EngineCommand.motion(
        acceleration: .zero, gyroscope: .zero, magnetic: SIMD3(0, 0, bad))
      #expect(throws: EngineError.self) { try command.encoded() }
    }
  }
}
