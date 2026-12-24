/// A position for Android's GPS, as the engine's `location` command takes it.
///
/// The engine keeps the newest one and answers each of Android's requests with
/// it, stamped with the time of the request. A position that does not change
/// only needs sending once.
public struct LocationFix: Equatable, Sendable {
  /// Degrees, -90 to 90.
  public var latitude: Double
  /// Degrees, -180 to 180.
  public var longitude: Double
  /// Metres.
  public var altitude: Double
  /// Radius in metres. The engine raises values under 1 to 1.
  public var accuracy: Double
  /// Metres per second. The engine moves a fix that has a speed along its
  /// bearing for up to a second.
  public var speed: Double
  /// Degrees clockwise from true north.
  public var bearing: Double

  public init(
    latitude: Double, longitude: Double, altitude: Double = 0, accuracy: Double = 10,
    speed: Double = 0, bearing: Double = 0
  ) {
    self.latitude = latitude
    self.longitude = longitude
    self.altitude = altitude
    self.accuracy = accuracy
    self.speed = speed
    self.bearing = bearing
  }

  /// The engine reads the fields by position, so all six are always sent.
  func encoded() throws(EngineError) -> String {
    // The range checks also reject NaN. The reason leaves the position out on purpose.
    guard (-90...90).contains(latitude), (-180...180).contains(longitude),
      [altitude, accuracy, speed, bearing].allSatisfy(\.isFinite)
    else { throw .invalidCommand("the location is out of range") }
    return "location \(latitude) \(longitude) \(altitude) \(accuracy) \(speed) \(bearing)"
  }
}
