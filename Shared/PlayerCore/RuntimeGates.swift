import EngineClient
import Foundation

/// Like CameraSettings, this belongs to one instance and is kept in its record.
public struct InstanceFeatures: Codable, Equatable, Sendable {
  public var image: Set<String> = []
  public var imageIdentity: String?

  public func cachedImage(for identity: String?, pending: Bool) -> Set<String> {
    // Older settings did not record the label. Do not reuse them across an update.
    if let imageIdentity { return imageIdentity == identity ? image : [] }
    return pending ? [] : image
  }
  public var returnFreeMemory = false
  public var returnFreeSpace = false
  public var allowLocalNetwork = false

  public init() {}

  public init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    imageIdentity = try values.decodeIfPresent(String.self, forKey: .imageIdentity)
    image = try values.decode(Set<String>.self, forKey: .image)
    returnFreeMemory = try values.decode(Bool.self, forKey: .returnFreeMemory)
    returnFreeSpace = try values.decodeIfPresent(Bool.self, forKey: .returnFreeSpace) ?? false
    allowLocalNetwork = try values.decodeIfPresent(Bool.self, forKey: .allowLocalNetwork) ?? false
  }

  public static func load(_ instance: UUID, store: InstanceStore = InstanceStore()) -> Self {
    store.setting("features", of: instance, fallback: Self())
  }

  public func save(_ instance: UUID, store: InstanceStore = InstanceStore()) throws {
    try store.save(self, as: "features", of: instance)
  }
}

public struct RuntimeGates: Sendable {
  public let camera: Bool
  public let memoryReturn: Bool
  public let spaceReturn: Bool
  public let localNetworkGuard: Bool
  public let instanceIdentity: Bool

  private let engineKnown: Bool

  public init(engine: Set<String>, image: Set<String>, engineKnown: Bool = true) {
    self.engineKnown = engineKnown
    // Without both parts, --cameras can leave Android with no working camera.
    camera = engine.contains("camera-facing") && image.contains("external-camera")
    memoryReturn = engine.contains("return-free-memory") && image.contains("virtio-balloon")
    spaceReturn = engine.contains("return-free-space")
    localNetworkGuard = engine.contains("local-network-guard")
    instanceIdentity = engine.contains(EngineWord.instanceIdentity)
  }

  public func spaceReturnMessage(enabled: Bool, unsupported: UInt64?) -> String? {
    guard spaceReturn, enabled, unsupported == 1 else { return nil }
    return "The disk on your Mac can’t reclaim space that Android frees."
  }

  public func localNetworkMessage(allowed: Bool) -> String {
    guard engineKnown else {
      return "Emulatte couldn’t check whether Android apps can reach your local network. Restart Android and try again."
    }
    guard localNetworkGuard else {
      return "This engine does not restrict local network access. Android apps may reach nearby devices and network services on this Mac."
    }
    if allowed {
      return "Changes take effect the next time Android starts. With access on, Android apps can reach nearby devices and network services on this Mac. macOS may also ask for permission. If you can’t connect, check Emulatte in System Settings > Privacy & Security > Local Network."
    }
    return "Off by default. Turn this on for local multiplayer, smart-home apps or servers on your network. Android apps can then reach nearby devices and network services on this Mac. macOS may also ask for permission. Changes take effect the next time Android starts."
  }

  /// The engine can change between starts. Only reuse the image's answer.
  static func bootOptions(
    for instance: UUID, engine: Set<String>, cameraAuthorized: Bool,
    imageIdentity: String? = nil, pending: Bool = false,
    store: InstanceStore = InstanceStore(), output: OutputPreferences = .standard
  ) -> (camera: EngineCamera?, arguments: [String]) {
    let saved = InstanceFeatures.load(instance, store: store)
    let gates = Self(engine: engine, image: saved.cachedImage(for: imageIdentity, pending: pending))
    let camera = gates.camera
      ? CameraSettings.load(instance, store: store).bootCamera(authorized: cameraAuthorized)
      : nil
    var arguments: [String] = []
    if let camera { arguments += ["--cameras", camera.rawValue] }
    if gates.memoryReturn && saved.returnFreeMemory { arguments.append("--return-free-memory") }
    if gates.spaceReturn && saved.returnFreeSpace { arguments.append("--return-free-space") }
    if gates.localNetworkGuard && saved.allowLocalNetwork { arguments.append("--allow-local-network") }
    if engine.contains(OutputLevel.feature) { arguments += output.load(instance).arguments }
    return (camera, arguments)
  }
}
