import Foundation

/// One finger or pointer that is down on a display.
public struct TouchContact: Equatable, Sendable {
  /// Identifies the contact for as long as it stays down.
  public var id: UInt32
  /// Position as a fraction of the display, from 0 at the left edge to 1 at
  /// the right. Values outside that range move to the nearest edge.
  public var x: Double
  /// Position as a fraction of the display, from 0 at the top to 1 at the bottom.
  public var y: Double

  public init(id: UInt32, x: Double, y: Double) {
    self.id = id
    self.x = x
    self.y = y
  }
}

/// A request to the engine. Displays are numbered 0 to 15.
public enum EngineCommand: Equatable, Sendable {
  /// Plugs in a display, or changes the mode of one that is plugged in.
  /// Sizes are pixels. The engine accepts 64 to 8192 per side and 24 to 240 Hz.
  case display(Int, width: Int, height: Int, refreshRate: Int = 60)
  /// Unplugs a display.
  case displayOff(Int)
  /// Replaces the full set of contacts on a display. A contact missing from
  /// the list is lifted, so an empty list lifts them all. The engine tracks
  /// ten contacts per display and ignores further ones.
  case touch(display: Int, contacts: [TouchContact])
  /// Presses or releases a key, given as a Linux input event code (1 to 248).
  case key(code: UInt16, isDown: Bool)
  /// Replaces the state of the guest's single gamepad.
  case gamepad(GamepadReport)
  /// Stops the guest's CPUs. Succeeds once none is running guest code, which
  /// can take up to five seconds. Later commands on the connection wait.
  case pause
  /// Lets the guest's CPUs run again.
  case resume
  /// Turns the Mac's microphone on or off for Android audio capture.
  case microphone(Bool)
  /// Sets the position Android's GPS reports until the next location command.
  case location(LocationFix)
  /// Stops answering Android's GPS. Android then repeats the last position it
  /// read since booting, or its built-in one in Mountain View.
  case locationOff
  /// Android device axes, in m/s² including gravity, rad/s and µT.
  case motion(acceleration: SIMD3<Double>, gyroscope: SIMD3<Double>, magnetic: SIMD3<Double>)
  /// Restores the engine's upright readings.
  case motionOff
  case surface(SurfaceCommand)
  /// Ends an update that waits, for the `disks-<n>` folder with this number.
  /// After `ok` the old release is gone and there is no way back.
  case updateConfirm(current: Int)
}

extension EngineCommand {
  /// The word in the engine's answer to `features` that says it takes `motion`.
  public static let motionFeature = "motion"

  // Use a separate control socket. After "ok\n" it only accepts binary
  // packets, so this command must never go through EngineControl.post.
  public static let cameraFeed = Data("camera feed\n".utf8)

  public static func cameraFrame(
    _ camera: EngineCamera, format: EngineCameraFormat, jpeg: Data
  ) throws(EngineError) -> Data {
    guard !jpeg.isEmpty, jpeg.count <= format.maximumJPEGBytes else {
      throw .invalidCommand("Camera frame does not fit the capture buffer.")
    }
    let header = [camera.index, UInt32(format.width), UInt32(format.height), UInt32(jpeg.count)]
    var packet = Data(capacity: 16 + jpeg.count)
    header.map { $0.littleEndian }.withUnsafeBytes { packet.append(contentsOf: $0) }
    packet.append(jpeg)
    return packet
  }

  static let displays = 0..<16
  static let touchRange = 32767.0

  /// The command as the engine reads it, without the line ending.
  func encoded() throws(EngineError) -> String {
    switch self {
    case .display(let index, let width, let height, let refreshRate):
      try Self.check(display: index)
      return "display \(index) \(width) \(height) \(refreshRate)"
    case .displayOff(let index):
      try Self.check(display: index)
      return "display \(index) off"
    case .touch(let index, let contacts):
      try Self.check(display: index)
      return contacts.reduce(into: "touch \(index)") { line, contact in
        line += " \(contact.id):\(Self.axis(contact.x)):\(Self.axis(contact.y))"
      }
    case .key(let code, let isDown):
      return "key \(code) \(isDown ? 1 : 0)"
    case .gamepad(let report):
      return report.encoded
    case .pause:
      return "pause"
    case .surface(let command):
      return try command.encoded()
    case .resume:
      return "resume"
    case .microphone(let enabled):
      return enabled ? "microphone on" : "microphone off"
    case .location(let fix):
      return try fix.encoded()
    case .motion(let a, let g, let m):
      let values = [a.x, a.y, a.z, g.x, g.y, g.z, m.x, m.y, m.z]
      guard values.allSatisfy({ Float($0).isFinite }) else {
        throw .invalidCommand("motion needs nine finite sensor values")
      }
      return "motion " + values.map { String($0) }.joined(separator: " ")
    case .motionOff:
      return "motion off"
    case .locationOff:
      return "location off"
    case .updateConfirm(let current):
      guard current > 0 else { throw .invalidCommand("update-confirm needs a folder number") }
      return "update-confirm \(current)"
    }
  }

  /// The engine answers `ok` to a display it does not have, so catch that here.
  static func check(display index: Int) throws(EngineError) {
    guard displays.contains(index) else {
      throw .invalidCommand("display \(index) is not in 0 to \(displays.upperBound - 1)")
    }
  }

  private static func axis(_ fraction: Double) -> Int {
    // The comparison also sends NaN to zero.
    fraction > 0 ? Int((min(fraction, 1) * touchRange).rounded()) : 0
  }
}
