import EngineClient
import Foundation
import RecordIO
import Synchronization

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
    _ change: OutputLevel.Change, for id: UUID? = nil, preferences: OutputPreferences = .standard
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
    if let id { preferences.save(wanted, for: id) }
  }

  package enum Result { case accepted, refused, unknown }

  package mutating func finish(
    _ result: Result, for id: UUID? = nil, preferences: OutputPreferences = .standard
  ) {
    let change = pending.removeFirst()
    switch result {
    case .accepted: acknowledged.apply(change)
    case .refused:
      // A newer choice takes precedence over this refusal.
      if let id { preferences.save(wanted, for: id) }
    case .unknown: break
    }
  }
}

// The manager writes the choice and prepares the next boot on different
// threads. A preferences read can still return the previous write.
package struct OutputPreferences {
  private final class Writes: Sendable {
    let levels = Mutex<[UUID: OutputLevel]>([:])
  }

  private static let manager = Writes()
  private let writes: Writes
  private let defaults: UserDefaults
  private let support: URL

  package static var standard: Self { Self(defaults: .standard) }

  init(defaults: UserDefaults, support: URL = PlayerPaths.support) {
    self.defaults = defaults
    self.support = support
    writes = defaults === UserDefaults.standard ? Self.manager : Writes()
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

  package func load(_ id: UUID) -> OutputLevel {
    writes.levels.withLock { $0[id] ?? persisted(id) }
  }

  private func persisted(_ id: UUID) -> OutputLevel {
    guard let data = defaults.data(forKey: Self.key(id)) else { return OutputLevel() }
    guard let saved = try? RecordFile.smallValue(Saved.self, data: data) else {
      RecordFile.logOnce("Could not read the saved Android sound settings.")
      return OutputLevel()
    }
    var level = OutputLevel(muted: saved.muted ?? false)
    if let gain = saved.gain, (0...1).contains(gain) { level.gain = gain }
    return level
  }

  package func save(_ level: OutputLevel, for id: UUID) {
    writes.levels.withLock { levels in
      let key = Self.key(id)
      if levels[id] == nil, let previous = defaults.data(forKey: key),
        (try? RecordFile.smallValue(Saved.self, data: previous)) == nil,
        RecoveredSettings.preserve(previous, record: key,
          message: "Emulatte couldn’t read the previous sound settings.", support: support) == nil
      { return }
      levels[id] = level
      defaults.set(try? JSONEncoder().encode(level), forKey: key)
    }
  }

  func forget(_ id: UUID) {
    writes.levels.withLock { levels in
      levels[id] = nil
      defaults.removeObject(forKey: Self.key(id))
    }
  }
}
