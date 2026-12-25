import EngineClient
import Foundation

/// Like CameraSettings, this belongs to one instance and is kept in its record.
public struct InstanceFeatures: Codable, Equatable, Sendable {
  public var image: Set<String> = []
  public var returnFreeMemory = false
  public var allowLocalNetwork = false

  public init() {}

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    image = try values.decode(Set<String>.self, forKey: .image)
    returnFreeMemory = try values.decode(Bool.self, forKey: .returnFreeMemory)
    allowLocalNetwork = try values.decodeIfPresent(Bool.self, forKey: .allowLocalNetwork) ?? false
  }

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
  public let localNetworkGuard: Bool

  public init(engine: Set<String>, image: Set<String>) {
    // Without both parts, --cameras can leave Android with no working camera.
    camera = engine.contains("camera-facing") && image.contains("external-camera")
    memoryReturn = engine.contains("return-free-memory") && image.contains("virtio-balloon")
    localNetworkGuard = engine.contains("local-network-guard")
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
    if gates.localNetworkGuard && saved.allowLocalNetwork { arguments.append("--allow-local-network") }
    return (camera, arguments)
  }
}
