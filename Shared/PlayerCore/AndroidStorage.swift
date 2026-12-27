import Foundation

/// Setup chooses the total Android reports, in decimal GB. Only the engine
/// argument for a new userdata.img is in whole GiB.
package struct AndroidStorage {
  package static let choicesGB = [16, 32, 64, 128, 256, 512]
  package static let suggestedGB = 64
  package static let bytesPerGB: Int64 = 1_000_000_000

  // The largest system image in the twelve lab sets was 1,180,057,600
  // bytes. Leave room for development images without a usable descriptor.
  static let fallbackBytes: Int64 = 2_000_000_000
  // Updates keep the data disk. Leave room for a larger system image
  // before Android rounds the total up to the next storage size.
  static let growthBytes: Int64 = 1_000_000_000

  let dataGiB: Int64
  let diagnostic: String?

  package static func label(_ gb: Int) -> String {
    InstanceStorage.formatted(Int64(gb) * bytesPerGB)
  }

  package enum DataDisk: Equatable, Sendable {
    case new
    case capacity(Int64)
    case checking
    case preparing
    case unavailable
  }

  package enum Activity { case idle, checking, starting, running }

  package static func disk(
    selected: UUID?, snapshot: InstanceSnapshot?, activity: Activity
  ) -> DataDisk {
    if let selected {
      guard let snapshot, snapshot.id == selected else {
        return activity == .checking ? .checking : .unavailable
      }
      if let bytes = snapshot.state.dataSize { return .capacity(bytes) }
      guard snapshot.state.kind == .none else { return .unavailable }
    }
    // A first start can create the disk and exit before the next state read.
    switch activity {
    case .idle: return .new
    case .checking: return .checking
    case .starting: return .preparing
    case .running: return .unavailable
    }
  }

  static func validate(_ gb: Int) throws {
    guard choicesGB.contains(gb) else {
      throw PlayerError("Choose 16, 32, 64, 128, 256 or 512 GB for Android.")
    }
  }

  init(totalGB: Int, systemBytes: Int64?) throws {
    try Self.validate(totalGB)
    let budget = Int64(totalGB) * Self.bytesPerGB - Self.growthBytes
    // Android 17 rounds the sum of /data and /system up to a storage
    // size. Use the image as an upper bound and round the disk down.
    let system: Int64
    if let systemBytes, systemBytes > 0, systemBytes <= budget - (1 << 30) {
      system = systemBytes
      diagnostic = nil
    } else {
      system = Self.fallbackBytes
      diagnostic = "No usable system image size in vbmeta_system.img. Allowed \(system) bytes for Android system files. Reserved \(Self.growthBytes) bytes for updates."
    }
    dataGiB = (budget - system) >> 30
  }
}
