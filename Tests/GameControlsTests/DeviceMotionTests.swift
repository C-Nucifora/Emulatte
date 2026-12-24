import Foundation
import Testing

@testable import GameControls

@Suite("Android motion sensors")
struct DeviceMotionTests {
  private func reading(_ sample: MotionReading?) throws -> MotionReading {
    try #require(sample)
  }

  private func check(_ actual: SIMD3<Double>, _ expected: SIMD3<Double>) {
    for i in 0..<3 { #expect(abs(actual[i] - expected[i]) < 1e-8) }
  }

  @Test func startsAtTheEngineRestValuesAndStopsTickingAtFullTilt() throws {
    var motion = DeviceMotion()
    motion.tilt(Vector(x: 1, y: 0), control: TiltControl(maxAngle: 90), at: 0)
    let start = try reading(motion.sample(at: 0))
    check(start.acceleration, SIMD3(0, 9.80665, 0))
    check(start.gyroscope, .zero)
    check(start.magnetic, SIMD3(0, 5.9, -48.4))

    let left = try reading(motion.sample(at: 1))
    check(left.acceleration, SIMD3(9.80665, 0, 0))
    check(left.gyroscope, .zero)
    check(left.magnetic, SIMD3(5.9, 0, -48.4))
    #expect(!motion.needsTicks)

    motion.tilt(Vector(x: 0, y: -1), control: TiltControl(maxAngle: 90), at: 1)
    let faceUp = try reading(motion.sample(at: 2))
    check(faceUp.acceleration, SIMD3(0, 0, 9.80665))
    check(faceUp.gyroscope, .zero)
    check(faceUp.magnetic, SIMD3(0, 48.4, 5.9))
  }

  @Test func sensorsAgreeHalfwayThroughATurn() throws {
    var motion = DeviceMotion()
    motion.tilt(Vector(x: 1, y: 0), control: TiltControl(maxAngle: 60, responseTime: 1), at: 0)
    let middle = try reading(motion.sample(at: 0.5))
    // At 30° the rate peaks and the only linear acceleration is centripetal.
    let rate = 1.875 * Double.pi / 3
    let cosine = sqrt(3.0) / 2
    check(middle.gyroscope, SIMD3(0, 0, rate))
    check(middle.magnetic, SIMD3(2.95, 5.9 * cosine, -48.4))
    check(middle.acceleration, SIMD3(9.80665 / 2, 9.80665 * cosine - 0.02 * rate * rate, 0))
  }

  @Test func diagonalTurnHasALocalGyroAxisAndPreservesFieldStrength() throws {
    var motion = DeviceMotion()
    motion.tilt(Vector(x: 1, y: -1), control: TiltControl(responseTime: 1), at: 0)
    let middle = try reading(motion.sample(at: 0.5))
    let angle = Double.pi / 6 / sqrt(2.0)
    let rate = 1.875 * angle
    check(middle.gyroscope, SIMD3(-rate, -rate * sin(angle / 2), rate * cos(angle / 2)))
    let field = middle.magnetic
    #expect(abs((field * field).sum() - (5.9 * 5.9 + 48.4 * 48.4)) < 1e-8)
  }

  @Test func rapidEventsShareOneSamplingDeadline() throws {
    var motion = DeviceMotion()
    let tilt = TiltControl(maxAngle: 90, responseTime: 0.1)
    motion.tilt(Vector(x: 1, y: 0), control: tilt, at: 0)
    let first = motion.sample(at: 0)
    #expect(first != nil)
    motion.shake(ShakeControl(bindings: []), at: 0.005)
    let early = motion.sample(at: 0.009)
    #expect(early == nil)
    let due = motion.sample(at: 0.01)
    #expect(due != nil)
    motion.tilt(Vector(x: -1, y: 0), control: tilt, at: 1)
    let reversal = try reading(motion.sample(at: 1 + 1.875 * .pi / 16.46 / 2))
    #expect(abs(reversal.gyroscope.z + 16.46) < 1e-8)
    let late = try reading(motion.sample(at: 3))
    check(late.gyroscope, .zero)
    #expect(!motion.needsTicks)
  }

  @Test func shakeGoesBothWaysAndLeavesAHeldTiltAlone() throws {
    var motion = DeviceMotion()
    motion.tilt(Vector(x: 1, y: 0), control: TiltControl(), at: 0)
    let held = try reading(motion.sample(at: 0.25))
    motion.shake(ShakeControl(bindings: [], strength: 12, duration: 0.5), at: 1)
    var offsets: [Double] = []
    for step in 0...25 {
      let sample = try reading(motion.sample(at: 1 + Double(step) / 50))
      offsets.append(sample.acceleration.x - held.acceleration.x)
      #expect(sample.acceleration.y == held.acceleration.y)
      #expect(sample.gyroscope == .zero)
      #expect(sample.magnetic == held.magnetic)
    }
    #expect(offsets.first == 0)
    #expect(offsets.last == 0)
    #expect(offsets.allSatisfy { abs($0) <= 12 })
    #expect(offsets.contains { $0 > 10 })
    #expect(offsets.contains { $0 < -10 })
    #expect(!motion.needsTicks)
  }
}
