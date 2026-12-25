import Foundation

// This file needs nothing from the Mac, so the rule also builds and runs on Linux.

public struct ImageRelease: Codable, Equatable, Sendable {
  public let version: String
  public let sequence: Int
  public let identity: String
  public let hashes: [String: String]
  public let android: AndroidFacts
  /// The lowest installed sequence that this release can replace in place.
  public let minimumReplaceableSequence: Int

  public init(
    version: String, sequence: Int, identity: String, hashes: [String: String], android: AndroidFacts,
    minimumReplaceableSequence: Int
  ) {
    self.version = version
    self.sequence = sequence
    self.identity = identity
    self.hashes = hashes
    self.android = android
    self.minimumReplaceableSequence = minimumReplaceableSequence
  }
}

/// What a release says about its Android system. The names are the manifest's.
public struct AndroidFacts: Codable, Equatable, Sendable {
  public struct SecurityPatch: Codable, Equatable, Sendable {
    public let system: String
    public let vendor: String
    public let boot: String

    public init(system: String, vendor: String, boot: String) {
      self.system = system
      self.vendor = vendor
      self.boot = boot
    }
  }

  public let avbKeySha256: String
  public let fingerprint: String
  public let rollbackIndex: Int
  public let securityPatch: SecurityPatch

  public init(
    avbKeySha256: String, fingerprint: String, rollbackIndex: Int, securityPatch: SecurityPatch
  ) {
    self.avbKeySha256 = avbKeySha256
    self.fingerprint = fingerprint
    self.rollbackIndex = rollbackIndex
    self.securityPatch = securityPatch
  }

  /// The manifest and the saved release use the same Android build fingerprint.
  /// brand/product/device:release/id/incremental:type/tags, in ASCII without spaces.
  public static func isFingerprint(_ text: String) -> Bool {
    guard text.utf8.count <= 255, text.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
    let groups = text.split(separator: ":", omittingEmptySubsequences: false)
      .map { $0.split(separator: "/", omittingEmptySubsequences: false) }
    return groups.map(\.count) == [3, 3, 2] && groups.joined().allSatisfy({ !$0.isEmpty })
  }

  /// Android and KeyMint refuse data that a newer system has used.
  public func isOlder(than other: Self) -> Bool {
    let (mine, theirs) = (securityPatch, other.securityPatch)
    // The dates are year, month and day with leading zeros, so text order is date order.
    return rollbackIndex < other.rollbackIndex || mine.system < theirs.system
      || mine.vendor < theirs.vendor || mine.boot < theirs.boot
  }
}

/// How a release can reach someone who has an Android instance.
public enum ImageReplacement: Equatable, Sendable {
  public enum Reason: Equatable, Sendable {
    /// Another key signed it. Android can't open the instance's data.
    case otherKey
    /// Its sequence is not higher.
    case notNewer
    /// It says that it can't replace a release this old.
    case tooFar
    /// It says it can, but its own facts say otherwise. The release is wrong.
    case contradiction
    /// The engine can't replace images in place.
    case engine
  }

  /// The same images. There is nothing to replace.
  case same
  /// Replace the system images and keep the instance's data.
  case inPlace
  /// Only a new instance can use it, and that starts with an empty Android.
  case newInstance(Reason)
}

extension ImageRelease {
  /// `installed` is the release that the instance runs, which can be older than
  /// the release in the store. The store has already compared this release with
  /// the app's own key and minimum sequence.
  public func replacement(of installed: ImageRelease, engineUpdatesInPlace: Bool) -> ImageReplacement {
    guard android.avbKeySha256 == installed.android.avbKeySha256 else { return .newInstance(.otherKey) }
    if identity == installed.identity { return .same }
    guard sequence > installed.sequence else { return .newInstance(.notNewer) }
    guard installed.sequence >= minimumReplaceableSequence else { return .newInstance(.tooFar) }
    // Android notices an upgrade by its fingerprint.
    guard !android.isOlder(than: installed.android), android.fingerprint != installed.android.fingerprint
    else { return .newInstance(.contradiction) }
    return engineUpdatesInPlace ? .inPlace : .newInstance(.engine)
  }
}
