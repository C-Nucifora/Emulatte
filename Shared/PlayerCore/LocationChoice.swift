import EngineClient
import Foundation

/// Where the location Android sees comes from.
public enum LocationMode: String, Codable, CaseIterable, Sendable {
  case off, fixed, mac
}

/// A place the user picked. The Mac's own position is never put in one.
public struct LocationPlace: Codable, Hashable, Sendable {
  public var name: String
  public var latitude: Double
  public var longitude: Double

  public init(name: String, latitude: Double, longitude: Double) {
    self.name = name
    self.latitude = latitude
    self.longitude = longitude
  }

  /// Reads "latitude, longitude" in decimal degrees. Nil for anything else.
  public init?(coordinates text: String) {
    let parts = text.split { $0 == "," || $0.isWhitespace }
    guard parts.count == 2, let latitude = Double(parts[0]), let longitude = Double(parts[1]),
      (-90...90).contains(latitude), (-180...180).contains(longitude)
    else { return nil }
    self.init(name: "\(latitude), \(longitude)", latitude: latitude, longitude: longitude)
  }

  var fix: LocationFix { LocationFix(latitude: latitude, longitude: longitude) }
}

public struct LocationChoice: Codable, Equatable, Sendable {
  public var mode: LocationMode
  /// Kept while another mode is selected, so it is there on return.
  public var place: LocationPlace?

  public init(mode: LocationMode = .off, place: LocationPlace? = nil) {
    self.mode = mode
    self.place = place
  }

  /// What a new session begins with. Any program of this Mac user can edit the
  /// saved choice, so unless that is trusted, only a click shares the Mac's own
  /// location again.
  public func restored(isTrusted: Bool) -> LocationChoice {
    mode == .mac && !isTrusted ? LocationChoice(mode: .off, place: place) : self
  }
}

/// Remembers the choice for each Android instance.
public struct LocationChoiceStore {
  static let key = "locationChoices"
  private let defaults: UserDefaults

  private let support: URL

  public init(defaults: UserDefaults = .standard, support: URL = PlayerPaths.support) {
    self.defaults = defaults
    self.support = support
  }

  public subscript(instance: String) -> LocationChoice {
    get { saved.value?[instance] ?? LocationChoice() }
    nonmutating set {
      let current = saved
      guard current.canReplace else { return }
      var choices = current.value ?? [:]
      choices[instance] = newValue
      guard choices.count <= 4_096, let data = try? JSONEncoder().encode(choices),
        data.count <= 4 << 20 else { return }
      defaults.set(data, forKey: Self.key)
    }
  }

  var readable: Bool { saved.value != nil }

  private var saved: SavedRecord<[String: LocationChoice]> {
    .json(Self.key, defaults: defaults,
          message: "Emulatte couldn’t read your location choices. Location sharing is off until you choose it again.",
          bytes: 4 << 20, keys: 4_096, values: 32_768, support: support)
  }
}
