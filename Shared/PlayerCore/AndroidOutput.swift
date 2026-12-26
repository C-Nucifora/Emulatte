import EngineClient
import Foundation
import RecordIO

package struct AndroidOutput: Sendable {
  package private(set) var acknowledged: OutputLevel
  private var pending: [OutputLevel.Change] = []
  package var next: OutputLevel.Change? { pending.first }
  package var wanted: OutputLevel {
    pending.reduce(into: acknowledged) { $0.apply($1) }
  }
  package var selected: OutputLevel {
    // Follow the pointer during a drag. Show mute only once the engine agrees.
    pending.reduce(into: acknowledged) { level, change in
      if case .volume = change { level.apply(change) }
    }
  }

  package init(_ level: OutputLevel) {
    acknowledged = level
  }

  package mutating func refresh(_ level: OutputLevel) { acknowledged = level }

  package mutating func select(
    _ change: OutputLevel.Change, for id: UUID? = nil, defaults: UserDefaults = .standard
  ) {
    // The first command may already be on the wire. Keep just the latest
    // slider position behind it, in order with any intervening mute.
    if case .volume = change, let index = pending.indices.dropFirst().first(where: {
      if case .volume = pending[$0] { return true }
      return false
    }) {
      pending.remove(at: index)
    }
    pending.append(change)
    // Stop can cancel the wait for a reply at any time.
    if let id { Self.save(wanted, for: id, defaults: defaults) }
  }

  package enum Result { case accepted, refused, unknown }

  package mutating func finish(
    _ result: Result, for id: UUID? = nil, defaults: UserDefaults = .standard
  ) {
    let change = pending.removeFirst()
    switch result {
    case .accepted: acknowledged.apply(change)
    case .refused:
      // A newer choice takes precedence over this refusal.
      if let id { Self.save(wanted, for: id, defaults: defaults) }
    case .unknown: break
    }
  }

  static func key(_ id: UUID) -> String { "androidOutput.\(id.uuidString)" }

  private struct Saved: Decodable {
    let gain: Double?
    let muted: Bool?

    enum CodingKeys: CodingKey { case gain, muted }

    init(from decoder: Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      gain = try? values.decode(Double.self, forKey: .gain)
      muted = try? values.decode(Bool.self, forKey: .muted)
    }
  }

  package static func load(_ id: UUID, defaults: UserDefaults = .standard) -> OutputLevel {
    guard let value = defaults.object(forKey: key(id)) else { return OutputLevel() }
    guard let data = value as? Data,
      let saved = try? RecordFile.smallValue(Saved.self, data: data)
    else {
      RecordFile.logOnce("Could not read the saved Android sound settings.")
      return OutputLevel()
    }
    var level = OutputLevel(muted: saved.muted ?? false)
    if let gain = saved.gain, (0...1).contains(gain) { level.gain = gain }
    return level
  }

  package static func save(_ level: OutputLevel, for id: UUID, defaults: UserDefaults = .standard) {
    defaults.set(try? JSONEncoder().encode(level), forKey: key(id))
  }
}
