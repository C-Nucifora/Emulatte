import EngineClient
import Foundation
import ImageStore

/// The engine and the key that the settings name, checked, for asking about an
/// instance and for changing its release. Make one off the main thread. It runs
/// the engine twice to learn its version and its words.
public struct InstanceTools: Sendable {
  let engine: InstanceEngine
  let boot: BootMode
  let store: InstanceStore
  public let features: Set<String>
  public let identity: EngineIdentity?

  init(
    binary: URL, boot: BootMode, store: InstanceStore,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws {
    engine = InstanceEngine(binary: binary, environment: environment)
    self.boot = boot
    self.store = store
    identity = try EngineBinary.identity(from: binary, environment: environment)
    features = try EngineBinary.features(from: binary, environment: environment)
  }

  public var developerEngine: Bool {
    if case .developer = boot { return true }
    return identity?.variant == "developer"
  }

  /// Recheck the folder shown in the picker. Selection alone never creates a
  /// record or installs images. An unstarted download needs its own package.
  func validateSelection(
    _ entry: InstanceEntry, boot mode: InstanceState.Boot, canChooseKey: Bool,
    downloaded: InstanceRecord.Release?
  ) throws -> InstanceState {
    let changed = PlayerError("This Android instance changed. Choose it again from the updated list.")
    guard let id = entry.instance, entry.folder.path == store.directory(id).path,
      entry.stillPresent()
    else { throw changed }
    try boot.checkEngine(identity: identity, features: features)
    guard features.contains(EngineWord.instanceState) else {
      throw PlayerError(InstanceText.engineTooOld)
    }
    let lock = try InstanceLock(folder: entry.folder)
    defer { withExtendedLifetime(lock) {} }
    let state = try engine.state(of: entry.folder)
    guard entry.stillPresent(), try InstanceRecord.read(in: entry.folder) == entry.record else {
      throw changed
    }
    if state.kind == .oldLayout {
      throw PlayerError(
        "This folder uses an older layout or contains files the engine can't open. Choose another instance. The folder and its data are still in place.")
    }
    // Select a restored folder so the Runtime page can offer its recovery.
    if state.isHeld(by: features) || InstanceRecovery(state.kind) != nil { return state }
    if let message = InstanceText.cannotStart(state.kind) { throw PlayerError(message) }
    if state.kind == .none {
      guard let downloaded, entry.record?.release == downloaded, entry.record?.waiting == nil else {
        throw PlayerError(InstanceText.noDisks)
      }
    }
    if let made = state.boot,
      let message = InstanceText.otherBoot(made: made, now: mode, canChooseKey: canChooseKey)
    {
      throw PlayerError(message)
    }
    return state
  }

  /// Recheck after the dialog, under the app locks. A stopped app can
  /// still have an engine finishing work on its behalf.
  private func requireIdle(_ folder: URL) throws {
    if features.contains(EngineWord.instanceHeld), try engine.state(of: folder).held == true {
      throw InstanceStore.engineBusy
    }
  }

  package func setAside(_ folder: URL) throws {
    _ = try store.setAside(folder) { try requireIdle(folder) }
  }

  public func checkRemoval(_ entry: InstanceEntry) throws -> InstanceState {
    guard features.contains(EngineWord.instanceState) else { throw PlayerError(InstanceText.engineTooOld) }
    let state = try engine.state(of: entry.folder)
    try store.checkRemoval(entry, state: state)
    return state
  }

  public func remove(_ entry: InstanceEntry) throws {
    guard features.contains(EngineWord.instanceState) else { throw PlayerError(InstanceText.engineTooOld) }
    try store.remove(entry, state: { try engine.state(of: entry.folder) })
  }

  /// Asks the engine and brings the app's record in line with its answer.
  /// A record is only written for an instance that the engine can use.
  public func snapshot(of id: UUID, known: [InstanceRecord.Release] = []) throws -> InstanceSnapshot {
    try snapshot(of: id, known: known, holding: nil)
  }

  func snapshot(
    of id: UUID, known: [InstanceRecord.Release] = [], holding lock: InstanceLock?,
    requiresDisks: Bool = false, revertFinished: Bool = false, runningHere: Bool = false
  ) throws -> InstanceSnapshot {
    guard features.contains(EngineWord.instanceState) else {
      throw PlayerError(InstanceText.engineTooOld)
    }
    let opened = try store.record(of: id)
    var record = opened.record
    let folder = store.directory(id)
    let state = try engine.state(of: folder)
    let inUse = !runningHere && state.isHeld(by: features)
    if !inUse, requiresDisks, state.kind == .none {
      throw PlayerError(InstanceText.noDisks, damagedInstance: folder)
    }
    if !inUse, InstanceText.cannotStart(state.kind) == nil {
      func reconcile(_ record: inout InstanceRecord) {
        record.follow(state, known: known)
        if revertFinished && state.kind == .pending { record.returning = nil }
      }
      reconcile(&record)
      if !opened.saved || record != opened.record {
        // A passive read can see the old state after an updater has recorded
        // the new release. Recheck under the lock before saving any change.
        if let lock {
          try lock.whileHeld {
            if opened.saved {
              record = try InstanceRecord.update(in: folder, reconcile) ?? record
            } else {
              try record.write(in: folder)
            }
          }
        } else if let writer = try? InstanceLock(folder: folder) {
          return try snapshot(
            of: id, known: known, holding: writer, requiresDisks: requiresDisks, revertFinished: revertFinished)
        }
      }
    }
    return InstanceSnapshot(
      folder: folder, record: record, state: state, engine: features,
      developerEngine: developerEngine, minimumRollback: boot.minimumRollback, runningHere: runningHere)
  }

  /// Notes the release that the first start of a new instance installs.
  func willInstall(_ release: InstanceRecord.Release?, in snapshot: InstanceSnapshot) throws
    -> InstanceSnapshot
  {
    guard let record = try InstanceRecord.update(in: snapshot.folder, { $0.release = release }) else {
      throw PlayerError("Emulatte couldn't find this Android instance. Check its folder and try again.")
    }
    return InstanceSnapshot(
      folder: snapshot.folder, record: record, state: snapshot.state,
      engine: features, developerEngine: developerEngine, minimumRollback: boot.minimumRollback)
  }

  /// A download for an unstarted instance may have finished after its first boot.
  func selectForFirstStart(_ release: ImageRelease, of id: UUID) throws {
    let lock = try InstanceLock(folder: store.directory(id))
    defer { withExtendedLifetime(lock) {} }
    let before = try snapshot(of: id, holding: lock)
    guard !before.inUse else { throw InstanceStore.engineBusy }
    guard before.state.kind == .none else {
      throw PlayerError("This Android instance changed. Check for updates again.")
    }
    _ = try willInstall(InstanceRecord.Release(release), in: before)
  }

  private func withKey<Value>(_ body: (URL) throws -> Value) throws -> Value {
    try boot.checkEngine(identity: identity, features: features)
    guard features.contains(EngineWord.updatesInPlace) else {
      throw PlayerError(UpdateDecision.Refusal.engineTooOld.explanation)
    }
    return try withBootKey(body)
  }

  private func withBootKey<Value>(_ body: (URL) throws -> Value) throws -> Value {
    let folder = FileManager.default.temporaryDirectory.appending(
      path: "emulatte-key-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    guard let key = try boot.keyFile(in: folder) else {
      throw PlayerError(UpdateDecision.Refusal.developer.explanation)
    }
    return try body(key)
  }

  /// The person accepts these directories for this instance, once.
  package struct Adoption: Equatable, Sendable {
    fileprivate let entry: InstanceEntry
    fileprivate let state: InstanceState
    fileprivate let manifest: InstanceEntry.ManifestStamp
    fileprivate let folders: [String: InstanceEntry.DiskFolder]

    package var detail: String {
      let names = folders.keys.sorted().joined(separator: ", ")
      return "This Android instance was copied, restored or changed outside Emulatte. The engine will accept the folder below and the disks listed in the instance’s record. Continue only if you recognise this copy and its data.\n\n\(entry.folder.path)\nDisk folders in this copy\n\(names)"
    }
  }

  package func checkAdoption(_ entry: InstanceEntry) throws -> Adoption {
    guard features.contains(EngineWord.instanceAdopt), features.contains(EngineWord.instanceState) else {
      throw PlayerError(InstanceText.engineTooOld)
    }
    try boot.checkEngine(identity: identity, features: features)
    guard let id = entry.instance, entry.folder.path == store.directory(id).path, entry.stillPresent()
    else { throw PlayerError(InstanceText.changedFolders) }
    let manifest = try entry.manifestStamp()
    let state = try engine.state(of: entry.folder)
    guard state.held != true else { throw InstanceStore.engineBusy }
    guard InstanceRecovery(state.kind) == .replaced, entry.stillPresent(),
      try InstanceRecord.read(in: entry.folder) == entry.record
    else { throw PlayerError(InstanceText.changedFolders) }
    let folders = try entry.diskFolders()
    guard !folders.isEmpty, try entry.manifestStamp() == manifest else {
      throw PlayerError(InstanceText.changedFolders)
    }
    for disks in [state.current, state.previous].compactMap({ $0 }) {
      guard folders["disks-\(disks.number)"] != nil else { throw PlayerError(InstanceText.changedFolders) }
    }
    return Adoption(entry: entry, state: state, manifest: manifest, folders: folders)
  }

  package func adopt(_ accepted: Adoption) throws {
    let entry = accepted.entry
    let manager = try SessionLock(support: store.support, shared: true)
    let lock = try InstanceLock(folder: entry.folder)
    defer { withExtendedLifetime((manager, lock)) {} }
    guard try checkAdoption(entry) == accepted else { throw PlayerError(InstanceText.changedFolders) }
    let refusal: EngineRefusal?
    switch boot {
    case .release:
      refusal = try withBootKey { key in
        try engine.adopt(instance: entry.folder, key: key, minimumRollback: boot.minimumRollback)
      }
    case .developer:
      // The developer engine accepts the same command and ignores the required key argument.
      refusal = try engine.adopt(instance: entry.folder, key: URL(filePath: "/dev/null"), minimumRollback: nil)
    }
    if let refusal {
      if let message = InstanceText.refusedStart(refusal) { throw PlayerError(message) }
      throw PlayerError("The engine couldn’t accept these Android disks. Check the instance folder and the Android public key, then try again.")
    }
    // A successful adoption can still leave an interrupted update's folder.
    let state = try engine.state(of: entry.folder)
    guard state.kind == .confirmed || state.kind == .pending || InstanceRecovery(state.kind) == .leftover
    else { throw PlayerError(InstanceText.cannotStart(state.kind) ?? InstanceText.noDisks) }
  }

  /// Runs `update` with the images of `release`, with Android stopped. It holds
  /// the instance's own lock. The record names the release first, so a crash at
  /// any point leaves the labels to say what happened. Nil means that the update
  /// waits. The second value is the instance afterwards, also after a refusal.
  public func update(
    _ id: UUID, images: URL, release: ImageRelease
  ) throws -> (refusal: EngineRefusal?, after: InstanceSnapshot) {
    let folder = store.directory(id)
    let lock = try InstanceLock(folder: folder)
    defer { withExtendedLifetime(lock) {} }
    try InstanceEngine.requireImages(in: images)
    // The offer can outlive the instance state it was based on. In particular,
    // never overwrite the record of an update that started in the meantime.
    let before = try snapshot(of: id, holding: lock)
    switch before.decision(for: release) {
    case .inPlace: break
    case .refused(let reason): throw PlayerError(reason.explanation)
    case .firstInstall, .upToDate:
      throw PlayerError("This Android instance changed. Check for updates again.")
    }
    let waiting = InstanceRecord.Release(release)
    let refusal: EngineRefusal?
    do {
      refusal = try withKey { key in
        guard try InstanceRecord.update(in: folder, { $0.waiting = waiting }) != nil else {
          throw PlayerError("Emulatte couldn't find this Android instance. Check its folder and try again.")
        }
        return try engine.update(
          images: images, instance: folder, key: key, label: InstanceEngine.label(release.identity),
          minimumRollback: boot.minimumRollback)
      }
    } catch {
      // Stopped halfway. The engine says which release is there now.
      _ = try? snapshot(of: id, known: [waiting], holding: lock)
      throw error
    }
    return (refusal, try snapshot(of: id, known: [waiting], holding: lock))
  }

  /// Runs `update --revert`, with Android stopped. It holds the instance's own lock.
  public func revert(_ id: UUID, automatic: Bool, current: Int) throws
    -> (refusal: EngineRefusal?, after: InstanceSnapshot)
  {
    let folder = store.directory(id)
    let lock = try InstanceLock(folder: folder)
    defer { withExtendedLifetime(lock) {} }
    let before = try snapshot(of: id, holding: lock)
    guard !before.inUse else { throw InstanceStore.engineBusy }
    if let problem = InstanceText.cannotStart(before.state.kind) { throw PlayerError(problem) }
    guard before.state.kind == .pending else {
      return (EngineRefusal(status: 80, subject: "update", word: "not-pending"), before)
    }
    guard before.state.current?.number == current else {
      throw PlayerError("A different Android update is waiting. Check the new version before going back.")
    }
    if automatic {
      guard features.contains(EngineWord.guardedRevert), before.state.started == false,
        before.state.attempts == 0, !before.confirmedBelowMinimum
      else { return (EngineRefusal(status: 80, subject: "update", word: "not-unused"), before) }
    }
    guard let previous = before.state.previous else {
      throw PlayerError(UpdateDecision.Refusal.unusable.explanation)
    }
    let refusal: EngineRefusal?
    var restoreSharing: (() -> Void)?
    do {
      refusal = try withKey { key in
        // An unused disk cannot contain a later revocation. The engine proves that
        // under its own lock only for an automatic revert.
        try Task.checkCancellation()
        guard try InstanceRecord.update(in: folder, { record in
          record.returning = .init(
            current: before.state.current, previous: previous, identity: before.state.current?.label,
            automatic: automatic,
            date: .now, id: UUID())
        }) != nil else {
          throw PlayerError("Emulatte couldn't find this Android instance. Check its folder and try again.")
        }
        if !automatic { restoreSharing = AccessibilityConsent.suspendForRevert(id) }
        return try engine.revert(
          instance: folder, key: key, minimumRollback: boot.minimumRollback,
          ifUnstarted: automatic ? current : nil)
      }
    } catch {
      _ = try? snapshot(of: id, holding: lock, revertFinished: true)
      throw error
    }
    let after = try snapshot(of: id, holding: lock, revertFinished: true)
    if refusal?.confirmsRevertRefusal == true, after.state.kind == .pending,
      after.state.current == before.state.current,
      after.state.previous == before.state.previous
    {
      restoreSharing?()
    }
    return (refusal, after)
  }
}

#if canImport(Darwin)
extension InstanceTools {
  init(files: RuntimeConfiguration.Files, store: InstanceStore = InstanceStore()) throws {
    // Probes, instance commands and startup all run the same checked engine.
    let environment = RuntimeChecks.inheritedEnvironment(
      ProcessInfo.processInfo.environment, isRelease: files.isRelease)
    try self.init(binary: files.engine, boot: files.boot, store: store, environment: environment)
  }
}

extension RuntimeConfiguration {
  /// Nil in attach mode, where the app manages no instance.
  public func instanceTools(
    bundled: BundledRuntime? = BundledRuntime.current,
    signing: any SignatureChecking = SystemSignatures()
  ) throws -> InstanceTools? {
    try checkedFiles(bundled: bundled, signing: signing).map { try InstanceTools(files: $0) }
  }

  /// What the engine says about one instance, with the app's record brought in
  /// line. Nil in attach mode. Call it off the main thread. It works while
  /// Android runs. The caller names the instance, so the answer never follows a
  /// selection that changed meanwhile.
  public func instanceSnapshot(
    of id: UUID, source: ImageSource? = nil, running: RuntimePlan? = nil
  ) throws -> InstanceSnapshot? {
    guard mode == .managed, let tools = try instanceTools() else { return nil }
    let lock = running?.selection?.id == id ? running?.lock : nil
    return try tools.snapshot(
      of: id, known: source?.knownReleases(for: id) ?? [], holding: lock,
      requiresDisks: selection?.id == id && images == nil, runningHere: lock != nil)
  }

  /// Goes back from the update that waits in one instance, with Android stopped.
  /// Call it off the main thread.
  public func goBack(_ id: UUID, automatic: Bool, current: Int) throws
    -> (refusal: EngineRefusal?, after: InstanceSnapshot)
  {
    guard mode == .managed, let tools = try instanceTools() else {
      throw PlayerError("The engine is not configured.")
    }
    return try tools.revert(id, automatic: automatic, current: current)
  }
}
#endif
