import Foundation

/// Playback on the Mac. Muting leaves the selected gain alone.
package struct OutputLevel: Codable, Equatable, Sendable {
  package static let feature = "output-gain"
  static let query = "output-level"
  static let replyBytes = 65_536
  package var gain: Double
  package var muted: Bool

  package init(gain: Double = 1, muted: Bool = false) {
    self.gain = gain
    self.muted = muted
  }

  package var arguments: [String] {
    var flags = ["--output-gain", String(gain)]
    if muted { flags.append("--output-muted") }
    return flags
  }

  package enum Change: Sendable {
    case volume(Double)
    case mute(Bool)

    var command: String {
      switch self {
      case .volume(let gain): return "output-gain \(gain)"
      case .mute(let muted): return "output-mute \(muted ? "on" : "off")"
      }
    }
  }

  package mutating func apply(_ change: Change) {
    switch change {
    case .volume(let gain): self.gain = gain
    case .mute(let muted): self.muted = muted
    }
  }

  // EngineControl already checked and removed the leading "ok".
  package init?(reply: String) {
    let fields = reply.split(separator: " ")
    guard fields.count == 2, fields[0].hasPrefix("gain="),
      let gain = Double(fields[0].dropFirst("gain=".count)), (0...1).contains(gain),
      fields[1] == "mute=on" || fields[1] == "mute=off"
    else { return nil }
    self.init(gain: gain == 0 ? 0 : gain, muted: fields[1] == "mute=on")
  }
}

extension EngineControl {
  package func outputLevel() async throws -> OutputLevel {
    let answer = try await reply(to: OutputLevel.query)
    guard let level = OutputLevel(reply: answer) else {
      throw EngineError.protocolViolation(line: answer)
    }
    return level
  }

  package func changeOutput(_ change: OutputLevel.Change) async throws {
    _ = try await reply(to: change.command)
  }
}
