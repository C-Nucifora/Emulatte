import CoreLocation
import EngineClient
import PlayerCore

/// The only part of Emulatte that calls Core Location. Creating one does not
/// prompt, and nothing updates until `start`.
@MainActor
final class LocationSource: NSObject {
  private let manager = CLLocationManager()
  var onAuthorization: ((LocationAuthorization) -> Void)?
  var onFix: ((LocationFix) -> Void)?

  override init() {
    super.init()
    manager.desiredAccuracy = kCLLocationAccuracyBest
    manager.delegate = self
  }

  var authorization: LocationAuthorization { Self.authorization(manager.authorizationStatus) }

  func requestPermission() { manager.requestWhenInUseAuthorization() }
  func start() { manager.startUpdatingLocation() }
  func stop() { manager.stopUpdatingLocation() }

  private nonisolated static func authorization(_ status: CLAuthorizationStatus)
    -> LocationAuthorization
  {
    switch status {
    case .notDetermined: .notDetermined
    case .restricted: .restricted
    case .denied: .denied
    case .authorizedAlways: .authorized
    @unknown default: .denied
    }
  }
}

// Core Location calls its delegate on the thread that made the manager, here the main one.
extension LocationSource: CLLocationManagerDelegate {
  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let authorization = Self.authorization(manager.authorizationStatus)
    MainActor.assumeIsolated { onAuthorization?(authorization) }
  }

  nonisolated func locationManager(
    _ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]
  ) {
    guard let location = locations.last,
      let fix = LocationFix.measured(
        latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
        horizontalAccuracy: location.horizontalAccuracy, altitude: location.altitude,
        verticalAccuracy: location.verticalAccuracy, speed: location.speed,
        course: location.course)
    else { return }
    MainActor.assumeIsolated { onFix?(fix) }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
    // Other errors are temporary and Core Location keeps trying.
    guard (error as? CLError)?.code == .denied else { return }
    MainActor.assumeIsolated { onAuthorization?(.denied) }
  }
}
