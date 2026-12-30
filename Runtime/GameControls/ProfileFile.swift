import Foundation
import RecordIO

/// Why a profile was refused.
public enum ProfileError: Error, Equatable, LocalizedError {
  /// Not JSON, or not shaped like a profile.
  case unreadable(String)
  case unsupportedVersion(Int)
  /// More than `ControlLimits.fileBytes`, or not a plain file.
  case tooLarge
  case tooDeep
  /// A value outside what the engine accepts.
  case invalid(String)

  public var errorDescription: String? {
    switch self {
    case .unreadable(let reason):
      "Emulatte couldn’t read this game controls profile. " + reason + (reason.hasSuffix(".") ? "" : ".")
    case .unsupportedVersion(let version):
      "This profile is version \(version). This app reads versions 1 to \(ControlProfile.currentVersion)."
    case .tooLarge:
      "This is not a game controls profile, or it is larger than \(ControlLimits.fileBytes / 1024) KB."
    case .tooDeep:
      "This profile is nested too deeply to read. Export your edits to a different folder."
    case .invalid(let reason):
      "This profile has a bad value: \(reason)."
    }
  }
}

extension ControlProfile {
  /// Reads and validates a profile file.
  public static func load(from data: Data) throws(ProfileError) -> ControlProfile {
    guard data.count <= ControlLimits.fileBytes else { throw .tooLarge }
    struct Header: Decodable { let version: Int }
    var profile: ControlProfile
    do {
      // The version comes first: a newer file may not decode as this one.
      let document = try CheckedJSON(data, bytes: ControlLimits.fileBytes, acceptsUTF8BOM: true)
      let version = try document.decode(Header.self).version
      guard (1...currentVersion).contains(version) else {
        throw ProfileError.unsupportedVersion(version)
      }
      profile = try document.decode(ControlProfile.self)
      // Older macros default to one run at recorded speed.
      profile.version = currentVersion
    } catch JSONScan.Failure.tooLarge {
      // The byte count already passed. The scan stopped before we could check the version.
      throw .tooDeep
    } catch let error as ProfileError {
      throw error
    } catch {
      throw .unreadable(describe(error))
    }
    try profile.validate()
    return profile
  }

  /// The profile as one JSON file. Invalid profiles are not written.
  public func fileData() throws(ProfileError) -> Data {
    try validate()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data: Data
    do {
      // Older players would silently ignore new playback settings in a version 2 file.
      var file = self
      let needsVersionThree = controls.contains { control in
        guard case .macro(let macro) = control.kind else { return false }
        return macro.repeatCount != 1 || macro.speed != .normal
      }
      if !needsVersionThree { file.version = 2 }
      data = try encoder.encode(file)
    } catch {
      throw .unreadable(Self.describe(error))
    }
    // It could not be read back.
    guard data.count <= ControlLimits.fileBytes else { throw .tooLarge }
    return data
  }

  private static func describe(_ error: any Error) -> String {
    guard let error = error as? DecodingError else { return error.localizedDescription }
    let context: DecodingError.Context
    switch error {
    case .typeMismatch(_, let found), .valueNotFound(_, let found):
      context = found
    case .keyNotFound(let key, let found):
      return "\(path(found.codingPath + [key])) is missing"
    case .dataCorrupted(let found):
      context = found
    @unknown default:
      return error.localizedDescription
    }
    let place = path(context.codingPath)
    return place.isEmpty ? context.debugDescription : "\(place): \(context.debugDescription)"
  }

  private static func path(_ keys: [any CodingKey]) -> String {
    keys.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
  }

  public func validate() throws(ProfileError) {
    guard version == Self.currentVersion else { throw .unsupportedVersion(version) }
    guard controls.count <= ControlLimits.controls else {
      throw .invalid("more than \(ControlLimits.controls) controls")
    }
    var ids: Set<String> = []
    var hasMouseLook = false
    var hasTilt = false
    for control in controls {
      guard !control.id.isEmpty else { throw .invalid("a control has an empty id") }
      guard control.id.count <= ControlLimits.textLength,
        control.label.count <= ControlLimits.textLength
      else {
        throw .invalid("an id or a label is longer than \(ControlLimits.textLength) characters")
      }
      guard control.allBindings.count <= ControlLimits.bindings else {
        throw .invalid("\(control.id) has more than \(ControlLimits.bindings) bindings")
      }
      guard ids.insert(control.id).inserted else {
        throw .invalid("two controls have the id \(control.id)")
      }
      if case .mouseLook = control.kind {
        guard !hasMouseLook else { throw .invalid("only one mouse-look control is allowed") }
        hasMouseLook = true
      }
      if case .tilt = control.kind {
        guard !hasTilt else { throw .invalid("only one tilt control is allowed") }
        hasTilt = true
      }
      try Checker(id: control.id).check(control)
    }
  }
}

private struct Checker {
  let id: String

  func check(_ control: Control) throws(ProfileError) {
    switch control.kind {
    case .tap(let body), .toggle(let body), .fire(let body):
      try point(body.at, "at")
    case .turbo(let body):
      try point(body.at, "at")
      try value(body.tapsPerSecond, "tapsPerSecond", 1...30)
    case .joystick(let body):
      try point(body.center, "center")
      try value(body.radius, "radius", 0.01...0.5)
      try value(body.deadZone, "deadZone", 0...0.9)
      try value(body.travelTime, "travelTime", 0...1)
      try holdable(body.up + body.down + body.left + body.right)
    case .mouseLook(let body):
      let region = body.region
      try value(region.width, "region.width", 0.05...1)
      try value(region.height, "region.height", 0.05...1)
      try value(region.x, "region.x", 0...1)
      try value(region.y, "region.y", 0...1)
      try value(region.x + region.width, "region.x + region.width", 0...1.000_001)
      try value(region.y + region.height, "region.y + region.height", 0...1.000_001)
      try value(body.sensitivity, "sensitivity", 0.05...20)
      try value(body.stickSpeed, "stickSpeed", 0.05...10)
      try value(body.deadZone, "deadZone", 0...0.9)
    case .swipe(let body):
      try point(body.from, "from")
      try value(body.angle, "angle", -360...360)
      try value(body.distance, "distance", 0.01...2)
      try value(body.duration, "duration", 0.01...5)
    case .pinchRotate(let body):
      try point(body.center, "center")
      try value(body.radius, "radius", 0.02...0.5)
      try value(body.zoomSpeed, "zoomSpeed", 0.1...10)
      try value(body.rotationSpeed, "rotationSpeed", 1...720)
      try holdable(
        body.zoomIn + body.zoomOut + body.rotateClockwise + body.rotateCounterclockwise)
    case .tilt(let body):
      try value(body.maxAngle, "maxAngle", ControlLimits.tiltAngle)
      try value(body.responseTime, "responseTime", ControlLimits.tiltResponse)
      try holdable(control.allBindings)
    case .shake(let body):
      try value(body.strength, "strength", ControlLimits.shakeStrength)
      try value(body.duration, "duration", ControlLimits.shakeDuration)
    case .macro(let body):
      let runs = ControlLimits.macroRuns
      guard runs.contains(body.repeatCount) else {
        throw .invalid("\(id) must run between \(runs.lowerBound) and \(runs.upperBound) times")
      }
      guard !body.steps.isEmpty else { throw .invalid("\(id) has no steps") }
      guard body.steps.count <= ControlLimits.macroSteps else {
        throw .invalid("\(id) has more than \(ControlLimits.macroSteps) steps")
      }
      for step in body.steps {
        switch step {
        case .tap(let at, let duration):
          try point(at, "steps.at")
          try value(duration, "steps.duration", ControlLimits.stepDuration)
        case .swipe(let from, let to, let duration):
          try point(from, "steps.from")
          try point(to, "steps.to")
          try value(duration, "steps.duration", ControlLimits.stepDuration)
        case .wait(let duration):
          try value(duration, "steps.duration", 0...60)
        }
      }
    }
  }

  private func point(_ point: ControlPoint, _ name: String) throws(ProfileError) {
    try value(point.x, "\(name).x", 0...1)
    try value(point.y, "\(name).y", 0...1)
  }

  private func value(
    _ number: Double, _ name: String, _ range: ClosedRange<Double>
  ) throws(ProfileError) {
    // NaN is in no range.
    guard range.contains(number) else {
      throw .invalid(
        "\(id) has \(name) \(number), outside \(range.lowerBound) to \(range.upperBound)")
    }
  }

  private func holdable(_ bindings: [InputBinding]) throws(ProfileError) {
    for case .scroll in bindings {
      throw .invalid("\(id) binds scrolling to something that has to be held")
    }
  }
}
