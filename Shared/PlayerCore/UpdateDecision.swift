import Foundation
import ImageStore

/// Whether a release may replace the Android of an instance and keep its data.
/// The app decides this before it downloads anything.
public enum UpdateDecision: Equatable, Sendable {
  /// The instance has no Android yet. Its first start installs the release.
  case firstInstall
  /// The instance runs this release.
  case upToDate
  /// The engine can replace the system images and keep the data.
  case inPlace
  case refused(Refusal)

  public enum Refusal: Equatable, Sendable {
    /// Another update waits for its confirm.
    case pending
    /// Another engine is still using these disks.
    case inUse
    /// The instance can't start, so nothing can replace its system.
    case unusable
    /// The developer engine runs it. That engine makes no updates.
    case developer
    /// Another key signed the release than the one the instance was made with.
    case otherKey
    /// The app has no note of the release that the instance runs.
    case unknownRelease
    /// Its sequence is not higher.
    case notNewer
    /// It says that it can't replace a release this old.
    case tooFar
    /// A lower Android version, security patch or rollback index.
    case older
    /// It says it can replace this release, but it has the same fingerprint.
    case contradiction
    /// The engine lacks `updates-in-place`.
    case engineTooOld
    /// The volume can't clone files.
    case noClone
  }

  /// - `running` is the app's note of the release that the instance runs.
  /// - `state` supplies the key, the patch levels and the rollback index, which
  ///   are the engine's to know.
  /// - `engine` is what the engine lists for `--features`.
  /// - `runningHere` means this app owns the running instance and its lock.
  public static func decide(
    offered: ImageRelease, running: InstanceRecord.Release?, state: InstanceState,
    engine: Set<String>, developerEngine: Bool, runningHere: Bool = false
  ) -> UpdateDecision {
    if !runningHere, state.isHeld(by: engine) { return .refused(.inUse) }
    switch state.kind {
    case .none: return .firstInstall
    case .pending: return .refused(.pending)
    case .oldLayout, .newLayout, .damaged, .other: return .refused(.unusable)
    case .confirmed: break
    }
    if let label = state.current?.label, label == offered.identity { return .upToDate }
    guard !developerEngine, case .green(let key) = state.boot else { return .refused(.developer) }
    guard offered.android.avbKeySha256 == key else { return .refused(.otherKey) }
    guard let running else { return .refused(.unknownRelease) }
    // The engine has read these from the signed images. The app's copy is only
    // for an engine that doesn't report them.
    let facts = AndroidFacts(
      avbKeySha256: key, fingerprint: running.android.fingerprint,
      rollbackIndex: state.rollback ?? running.android.rollbackIndex,
      securityPatch: state.android?.patch ?? running.android.securityPatch)
    let installed = ImageRelease(
      version: running.version, sequence: running.sequence, identity: running.identity, hashes: [:],
      android: facts, minimumReplaceableSequence: 1)
    switch offered.replacement(of: installed, engineUpdatesInPlace: true) {
    case .same: return .upToDate
    case .newInstance(.otherKey): return .refused(.otherKey)
    case .newInstance(.notNewer): return .refused(.notNewer)
    case .newInstance(.tooFar): return .refused(.tooFar)
    case .newInstance(.contradiction):
      return .refused(offered.android.isOlder(than: facts) ? .older : .contradiction)
    case .newInstance(.engine), .inPlace: break
    }
    if let version = state.android?.version, let offeredVersion = androidVersion(of: offered),
      offeredVersion.compare(version, options: .numeric) == .orderedAscending
    {
      return .refused(.older)
    }
    guard engine.contains(EngineWord.updatesInPlace) else { return .refused(.engineTooOld) }
    return state.canClone ? .inPlace : .refused(.noClone)
  }

  /// The release field of `brand/product/device:release/id/incremental:type/tags`.
  private static func androidVersion(of release: ImageRelease) -> String? {
    let groups = release.android.fingerprint.split(separator: ":")
    guard groups.count == 3, let version = groups[1].split(separator: "/").first else { return nil }
    return String(version)
  }
}

/// One instance at one moment: the app's record and what the engine says.
public struct InstanceSnapshot: Equatable, Sendable {
  public let folder: URL
  public let record: InstanceRecord
  public let state: InstanceState
  /// What the engine lists for `--features`.
  public let engine: Set<String>
  public let developerEngine: Bool
  private let runningHere: Bool
  /// While an update waits, the engine's confirmed index still describes the
  /// previous release. Only the engine can decide when it reports no index.
  public let confirmedBelowMinimum: Bool

  public init(
    folder: URL, record: InstanceRecord, state: InstanceState, engine: Set<String>,
    developerEngine: Bool, minimumRollback: Int? = nil, runningHere: Bool = false
  ) {
    self.folder = folder
    self.record = record
    self.state = state
    self.engine = engine
    self.developerEngine = developerEngine
    self.runningHere = runningHere
    if case .green = state.boot, let index = state.rollback, let minimumRollback {
      confirmedBelowMinimum = index < minimumRollback
    } else {
      confirmedBelowMinimum = false
    }
  }

  public var id: UUID { record.id }
  package var inUse: Bool { !runningHere && state.isHeld(by: engine) }

  package var imageIdentity: String? {
    state.current?.label ?? state.current?.vbmeta ?? record.release?.identity
  }

  /// Only a release identified by the pending disks can authorize confirmation.
  /// The engine supplies their label and the signing key, but no fingerprint.
  var pendingFingerprint: String? {
    guard let release = record.waiting, release.identifiesPending(state, previous: record.release)
    else { return nil }
    return release.android.fingerprint
  }

  public func decision(for release: ImageRelease) -> UpdateDecision {
    UpdateDecision.decide(
      offered: release, running: record.release, state: state, engine: engine,
      developerEngine: developerEngine, runningHere: runningHere)
  }
}

extension UpdateDecision.Refusal {
  /// Says what stops the update and what the person can do.
  public var explanation: String {
    switch self {
    case .pending:
      "An Android update is already waiting. Finish it before installing another update."
    case .inUse: InstanceStore.engineBusy.message
    case .unusable:
      "Emulatte can’t update this Android instance because it can’t start. Restore the whole instance from a backup. \(RuntimeLabels.startFresh)"
    case .developer:
      "This Android instance ran without verification, so Emulatte can’t update it. \(RuntimeLabels.startFresh)"
    case .otherKey:
      "A different key signed this release, so it can’t open your apps and data. \(RuntimeLabels.startFresh)"
    case .unknownRelease:
      "Emulatte can't identify this Android release, so it can't tell whether the update keeps your data. Restore the matching Instance.json from a backup to check again. Setting up another Android leaves this folder in place and starts with an empty data disk."
    case .notNewer:
      "This release is not newer than the Android you have. There is nothing to install."
    case .tooFar:
      "This release can't take over the data of an Android as old as yours. Your Android keeps working as it is. Using the new release means starting with an empty Android."
    case .older:
      "This release has an older Android version or security patch than the Android you have. Android couldn't open your data with it, so Emulatte won't install it. Wait for a newer release."
    case .contradiction:
      "This release says it can update your Android, but it carries the same build. Emulatte won't install it. Wait for a newer release."
    case .engineTooOld:
      "This version of Emulatte can't update Android in place. Update Emulatte, then check again."
    case .noClone:
      "The volume that holds this Android can't clone files. Emulatte needs that to keep your old Android until the new one has started, so it can't update here. Your Android keeps working as it is."
    }
  }
}
