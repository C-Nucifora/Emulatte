import EngineClient
import Foundation

/// Like CameraSettings, this belongs to one private image snapshot and data disk.
public struct InstanceFeatures: Codable, Equatable, Sendable {
  public var image: Set<String> = []
  public var returnFreeMemory = false

  public init() {}

  public static func load(_ instance: UUID, defaults: UserDefaults = .standard) -> Self {
    guard let data = defaults.data(forKey: "features.\(instance)"),
      let saved = try? JSONDecoder().decode(Self.self, from: data)
    else { return Self() }
    return saved
  }

  public func save(_ instance: UUID, defaults: UserDefaults = .standard) {
    defaults.set(try? JSONEncoder().encode(self), forKey: "features.\(instance)")
  }
}

public struct RuntimeGates: Sendable {
  public let camera: Bool
  public let memoryReturn: Bool

  public init(engine: Set<String>, image: Set<String>) {
    // Without both parts, --cameras can leave Android with no working camera.
    camera = engine.contains("camera-facing") && image.contains("external-camera")
    memoryReturn = engine.contains("return-free-memory") && image.contains("virtio-balloon")
  }

  /// The engine can change between starts. Only reuse the image's answer.
  static func bootOptions(
    for instance: UUID, engine: Set<String>, cameraAuthorized: Bool, defaults: UserDefaults = .standard
  ) -> (camera: EngineCamera?, arguments: [String]) {
    let saved = InstanceFeatures.load(instance, defaults: defaults)
    let gates = Self(engine: engine, image: saved.image)
    let camera = gates.camera
      ? CameraSettings.load(instance, defaults: defaults).bootCamera(authorized: cameraAuthorized)
      : nil
    var arguments: [String] = []
    if let camera { arguments += ["--cameras", camera.rawValue] }
    if gates.memoryReturn && saved.returnFreeMemory { arguments.append("--return-free-memory") }
    return (camera, arguments)
  }
}
