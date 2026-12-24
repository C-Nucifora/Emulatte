import Foundation

/// Android's portrait axes are right (+X), top (+Y) and out of the screen (+Z).
/// Rotation is counterclockwise looking from the positive end of each axis.
/// https://developer.android.com/develop/sensors-and-location/sensors/sensors_overview#sensors-coords
/// https://developer.android.com/develop/sensors-and-location/sensors/sensors_motion
public struct MotionReading: Equatable, Sendable {
  public let acceleration: SIMD3<Double>  // m/s², including gravity
  public let gyroscope: SIMD3<Double>  // rad/s
  public let magnetic: SIMD3<Double>  // µT

  // The engine's upright phone faces the player. Its back points north.
  static let rest = MotionReading(
    acceleration: SIMD3(0, 9.80665, 0), gyroscope: .zero, magnetic: SIMD3(0, 5.9, -48.4))
}

/// Roll about Z, then pitch about the phone's X. Heading stays fixed.
/// A left lean has positive roll. Pushing the top away has negative pitch.
/// Each Vector stores roll in x and pitch in y, in radians.
private struct Orientation {
  var angles: Vector
  var rates = Vector.zero
  var accelerations = Vector.zero

  func reading(shake: Double) -> MotionReading {
    let cr = cos(angles.x), sr = sin(angles.x)
    let cp = cos(angles.y), sp = sin(angles.y)
    // Inverse rotation into the device frame. Both reference vectors have x = 0.
    func local(_ v: SIMD3<Double>) -> SIMD3<Double> {
      SIMD3(sr * v.y, cp * cr * v.y + sp * v.z, -sp * cr * v.y + cp * v.z)
    }

    // The roll axis in device coordinates is (0, sin(pitch), cos(pitch)).
    let omega = SIMD3(rates.y, sp * rates.x, cp * rates.x)
    let alphaZ = cp * accelerations.x - sp * rates.y * rates.x
    // Sensor 2 cm above the pivot. Add tangential and centripetal acceleration:
    // α × r + ω × (ω × r), with r = (0, 0.02, 0) in device coordinates.
    let linear = SIMD3(
      omega.x * omega.y - alphaZ, -omega.x * omega.x - omega.z * omega.z,
      omega.z * omega.y + accelerations.y) * 0.02
    return MotionReading(
      acceleration: local(MotionReading.rest.acceleration) + linear + SIMD3(shake, 0, 0),
      gyroscope: omega, magnetic: local(MotionReading.rest.magnetic))
  }
}

struct DeviceMotion: Sendable {
  private struct Turn: Sendable {
    let start: Double
    let change: Vector
  }

  private var turns: [Turn] = []
  private var response = 0.0
  private var target = Vector.zero
  private var burst: (start: Double, control: ShakeControl)?
  private var nextSample = 0.0

  var needsTicks: Bool { !turns.isEmpty || burst != nil }
  var isActive: Bool { needsTicks || target != .zero }

  mutating func reset() {
    // Keep the sampling deadline across focus and profile changes.
    turns.removeAll()
    target = .zero
    burst = nil
  }

  mutating func tilt(_ direction: Vector, control: TiltControl, at time: Double) {
    let angle = control.maxAngle * .pi / 180
    let goal = direction * (angle / max(1, direction.length))
    guard goal != target else { return }
    // The peak slope of smootherstep is 1.875. Even a full reversal must
    // fit the gyroscope's 16.46 rad/s range.
    response = max(control.responseTime, 1.875 * 2 * angle / 16.46)
    turns.append(Turn(start: time, change: goal - target))
    target = goal
  }

  mutating func shake(_ control: ShakeControl, at time: Double) {
    burst = (time, control)
  }

  mutating func sample(at time: Double) -> MotionReading? {
    guard needsTicks, time >= nextSample else { return nil }
    nextSample = time + 0.01  // The engine's fastest sensor period is 10 ms.
    turns.removeAll { time >= $0.start + response }
    var pose = Orientation(angles: target)
    // Blend changes over the response interval. A new mouse event must not
    // restart an unfinished turn. The first two derivatives vanish at both ends.
    for turn in turns {
      let t = (time - turn.start) / response
      let position = t * t * t * (10 + t * (6 * t - 15))
      let speed = 30 * t * t * (1 - t) * (1 - t) / response
      let acceleration = 60 * t * (1 - t) * (1 - 2 * t) / (response * response)
      pose.angles = pose.angles - turn.change * (1 - position)
      pose.rates = pose.rates + turn.change * speed
      pose.accelerations = pose.accelerations + turn.change * acceleration
    }
    return pose.reading(shake: shakeAcceleration(at: time))
  }

  private mutating func shakeAcceleration(at time: Double) -> Double {
    guard let burst else { return 0 }
    let duration = burst.control.duration
    if time >= burst.start + duration {
      self.burst = nil
      return 0
    }
    // Whole cycles near 6 Hz, with a smooth envelope at both ends.
    let cycles = (6 * duration).rounded()
    let phase = .pi * ((time - burst.start) / duration)
    return burst.control.strength * sin(phase) * sin(phase) * sin(2 * cycles * phase)
  }
}
