import EngineClient
import Foundation

/// Like CameraSettings, this belongs to one instance and is kept in its record.
public struct InstanceFeatures: Codable, Equatable, Sendable {
  public var image: Set<String> = []
  public var returnFreeMemory = false

  public init() {}

  public static func load(_ instance: UUID, store: InstanceStore = InstanceStore()) -> Self {
    store.setting("features", of: instance, fallback: Self())
  }

  public func save(_ instance: UUID, store: InstanceStore = InstanceStore()) {
    store.save(self, as: "features", of: instance)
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
    for instance: UUID, engine: Set<String>, cameraAuthorized: Bool,
    store: InstanceStore = InstanceStore()
  ) -> (camera: EngineCamera?, arguments: [String]) {
    let saved = InstanceFeatures.load(instance, store: store)
    let gates = Self(engine: engine, image: saved.image)
    let camera = gates.camera
      ? CameraSettings.load(instance, store: store).bootCamera(authorized: cameraAuthorized)
      : nil
    var arguments: [String] = []
    if let camera { arguments += ["--cameras", camera.rawValue] }
    if gates.memoryReturn && saved.returnFreeMemory { arguments.append("--return-free-memory") }
    return (camera, arguments)
  }
}
