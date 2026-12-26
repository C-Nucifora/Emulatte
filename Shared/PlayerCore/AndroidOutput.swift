import EngineClient
import Foundation

package struct AndroidOutput: Sendable {
  package private(set) var acknowledged: OutputLevel
  private var pending: [OutputLevel.Change] = []
  package var next: OutputLevel.Change? { pending.first }
  package var selected: OutputLevel {
    pending.reduce(into: acknowledged) { $0.apply($1) }
  }

  package init(_ level: OutputLevel) {
    acknowledged = level
  }

  package mutating func refresh(_ level: OutputLevel) { acknowledged = level }

  package mutating func select(_ change: OutputLevel.Change) {
    pending.append(change)
  }

  package mutating func finish(succeeded: Bool) {
    let change = pending.removeFirst()
    if succeeded { acknowledged.apply(change) }
  }

  static func key(_ id: UUID) -> String { "androidOutput.\(id.uuidString)" }

  package static func load(_ id: UUID, defaults: UserDefaults = .standard) -> OutputLevel {
    guard let data = defaults.data(forKey: key(id)),
      let level = try? JSONDecoder().decode(OutputLevel.self, from: data),
      (0...1).contains(level.gain)
    else { return OutputLevel() }
    return level
  }

  package static func save(_ level: OutputLevel, for id: UUID, defaults: UserDefaults = .standard) {
    defaults.set(try? JSONEncoder().encode(level), forKey: key(id))
  }
}
