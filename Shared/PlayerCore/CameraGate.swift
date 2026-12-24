import EngineClient
import Foundation

/// Whether this build may offer the Mac's camera to Android at all.
///
/// `--cameras` replaces Android's emulated cameras. Without the lens facing
/// control in the engine and `external_camera_config.xml` in the image, Android
/// is left with no camera that works. While the gate is closed the Sharing page
/// leaves the camera out, and the engine always starts without `--cameras`.
public struct CameraGate: Sendable {
  /// A hidden default, off unless someone sets it. Make it on by default here
  /// once a released engine and image both have their part. To try it earlier:
  /// `defaults write org.local.emulatte cameraSharingReady -bool YES`
  public static let key = "cameraSharingReady"

  public let isOpen: Bool

  /// - Parameter engineReportsFacing: What the engine says about the lens facing
  ///   control, or nil if it cannot be asked yet. An engine that says no keeps
  ///   the gate closed whatever the default is.
  public init(defaults: UserDefaults = .standard, engineReportsFacing: Bool? = nil) {
    isOpen = defaults.bool(forKey: Self.key) && engineReportsFacing != false
  }
}

extension CameraSettings {
  /// The camera to start the engine with, or nil to leave out `--cameras`.
  static func bootCamera(
    for instance: UUID, authorized: Bool, defaults: UserDefaults, gate: CameraGate
  ) -> EngineCamera? {
    guard gate.isOpen else { return nil }
    return load(instance, defaults: defaults).bootCamera(authorized: authorized)
  }
}
