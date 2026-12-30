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
    downloaded: InstanceRecord.Release?, hasSelection: Bool = false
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
    // An installed instance can still be selected to see when it becomes free.
    // Don't offer setup or a recovery question while the engine changes its disks.
    if state.isHeld(by: features), state.kind != .confirmed, state.kind != .pending {
      throw InstanceStore.engineBusy
    }
    if state.kind == .oldLayout {
      throw PlayerError(InstanceText.oldFolder, offersRemoval: true)
    }
    try checkOrigin(of: id, state)
    if let message = InstanceText.cannotStart(state.kind, leftover: state.leftover) {
      throw PlayerError(message)
    }
    if state.kind == .none {
      guard let downloaded, entry.record?.release == downloaded, entry.record?.waiting == nil else {
        throw PlayerError(InstanceText.noDisks(hasSelection: hasSelection))
      }
    }
    if let made = state.boot,
      let message = InstanceText.otherBoot(made: made, now: mode, canChooseKey: canChooseKey)
    {
      throw PlayerError(message)
    }
    return state
  }

  /// Keep the folder opened before confirmation while the engine rechecks it off the main thread.
  package func setAside(_ folder: URL, checking expected: InstanceFolder? = nil) throws {
    _ = try store.setAside(folder, checking: expected, tools: self) { true }
  }

  public func checkRemoval(_ entry: InstanceEntry) throws -> InstanceState {
    guard features.contains(EngineWord.instanceState) else { throw PlayerError(InstanceText.cannotCheckRemoval) }
    let state = try engine.removalState(of: entry.folder, features: features)
    try store.checkRemoval(entry, state: state)
    return state
  }

  public func remove(_ entry: InstanceEntry, confirmed: InstanceState? = nil) throws {
    try remove(entry, confirmed: confirmed, holding: nil)
  }

  func remove(_ entry: InstanceEntry, confirmed: InstanceState?, holding lock: SessionLock?) throws {
    guard features.contains(EngineWord.instanceState) else { throw PlayerError(InstanceText.cannotCheckRemoval) }
    try store.remove(
      entry, state: { try engine.removalState(of: entry.folder, features: features) },
      confirmed: confirmed, holding: lock)
  }

  /// A refresh can repair a record from existing disks. With none, keep the
  /// saved record intact until the person agrees to set up Android.
  public func snapshot(of id: UUID, known: [InstanceRecord.Release] = []) throws -> InstanceSnapshot {
    try snapshot(of: id, known: known, holding: nil, missingDisks: .inspect)
  }

  enum MissingDisks {
    case inspect, refuse, ask
  }

  /// A saved instance can still have its image folder after losing its disks.
  /// Pause before writing its record or preparing an empty data disk.
  package struct NeedsDiskConfirmation: Error {
    package let folder: InstanceFolder
  }

  /// After a command, its result on disk decides what goes in the record,
  /// even if the caller cancelled while the engine was working.
  enum CompletedChange: Sendable {
    case update, revert
  }

  func snapshot(
    of id: UUID, known: [InstanceRecord.Release] = [], holding lock: InstanceLock?,
    missingDisks: MissingDisks = .inspect, after change: CompletedChange? = nil,
    runningHere: Bool = false,
    readState: (InstanceEngine, URL) throws -> InstanceState = { try $0.state(of: $1) }
  ) throws -> InstanceSnapshot {
    guard features.contains(EngineWord.instanceState) else {
      throw PlayerError(InstanceText.engineTooOld)
    }
    let folder = store.directory(id)
    let directory = try lock?.directory ?? (missingDisks == .ask ? InstanceFolder(folder) : nil)
    try directory?.check(folder)
    let opened = try store.record(of: id)
    var record = opened.record
    if change == nil { try Task.checkCancellation() }
    let state = try readState(engine, folder)
    // A state reply can arrive before the helper notices cancellation.
    if change == nil { try Task.checkCancellation() }
    try directory?.check(folder)
    // A slow read can outlive the process and its lock. Only our running engine
    // can report a hold that still lets us reconcile the record.
    let ownEngine = runningHere && lock?.isHeld == true
    let inUse = !ownEngine && state.isHeld(by: features)
    if !inUse, state.kind == .none {
      switch missingDisks {
      case .inspect: break
      case .refuse: throw PlayerError(InstanceText.noDisks(hasSelection: true), damagedInstance: folder)
      case .ask:
        guard let directory else { throw PlayerError(InstanceText.changedInstance) }
        throw NeedsDiskConfirmation(folder: directory)
      }
    }
    if !inUse, InstanceText.cannotStart(state.kind) == nil {
      func reconcile(_ record: inout InstanceRecord) {
        record.follow(state, known: known)
        if change == .revert && state.kind == .pending { record.returning = nil }
      }
      reconcile(&record)
      if state.kind != .none, !opened.saved || record != opened.record {
        // A passive read can see the old state after an updater has recorded
        // the new release. Recheck under the lock before saving any change.
        if let lock {
          try lock.whileHeld {
            try lock.directory.check(folder)
            if opened.saved {
              record = try InstanceRecord.update(in: folder) { latest in
                // An edit to any instance can hold the record lock while we wait.
                if change == nil { try Task.checkCancellation() }
                reconcile(&latest)
              } ?? record
            } else {
              if change == nil { try Task.checkCancellation() }
              try record.write(in: folder)
            }
          }
        } else if let writer = try? InstanceLock(folder: folder) {
          return try snapshot(
            of: id, known: known, holding: writer, missingDisks: missingDisks, after: change,
            readState: readState)
        }
      }
    }
    return InstanceSnapshot(
      folder: folder, record: record, state: state, engine: features,
      developerEngine: developerEngine, minimumRollback: boot.minimumRollback, runningHere: ownEngine)
  }

  /// Only now have the images and storage choice passed their checks. Reconcile
  /// the latest settings and the first release in one write, even on a new folder.
  func willInstall(
    _ release: InstanceRecord.Release?, in snapshot: InstanceSnapshot, checking directory: InstanceFolder? = nil
  ) throws -> InstanceSnapshot {
    let changed = PlayerError("This Android instance changed. Check for updates again.")
    guard !snapshot.inUse else { throw InstanceStore.engineBusy }
    guard snapshot.state.kind == .none else { throw changed }
    // Verifying the images can take time. Check again before writing the first release.
    if features.contains(EngineWord.instanceHeld) {
      let current = try engine.state(of: snapshot.folder)
      guard current.held != true else { throw InstanceStore.engineBusy }
      guard current.kind == .none else { throw changed }
      try directory?.check(snapshot.folder)
    }
    let initial = InstanceRecord(id: snapshot.id, name: "Android", created: snapshot.record.created)
    guard let record = try InstanceRecord.update(
      in: snapshot.folder, recoveringIn: nil, creating: initial,
      { record in
        try Task.checkCancellation()
        guard record.release == snapshot.record.release else { throw changed }
        record.follow(snapshot.state)
        record.release = release
      })
    else { throw changed }
    return InstanceSnapshot(
      folder: snapshot.folder, record: record, state: snapshot.state,
      engine: features, developerEngine: developerEngine, minimumRollback: boot.minimumRollback)
  }

  /// A download for an unstarted instance may have finished after its first boot.
  func selectForFirstStart(_ release: ImageRelease, of id: UUID) throws {
    let lock = try InstanceLock(folder: store.directory(id))
    defer { withExtendedLifetime(lock) {} }
    let before = try snapshot(of: id, holding: lock)
    try lock.directory.check(before.folder)
    _ = try willInstall(InstanceRecord.Release(release), in: before, checking: lock.directory)
  }

  private func withKey<Value>(_ body: (URL) throws -> Value) throws -> Value {
    try boot.checkEngine(identity: identity, features: features)
    guard features.contains(EngineWord.updatesInPlace) else {
      throw PlayerError(UpdateDecision.Refusal.engineTooOld.explanation)
    }
    return try withKeyFile { key in
      guard let key else { throw PlayerError(UpdateDecision.Refusal.developer.explanation) }
      return try body(key)
    }
  }

  /// Nil for the developer engine, which takes no key.
  func withKeyFile<Value>(_ body: (URL?) throws -> Value) throws -> Value {
    let folder = PlayerData.Scratch.key.makeURL(in: PlayerData.current.temporary)
    try FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: folder) }
    return try body(try boot.keyFile(in: folder))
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
    try InstanceEngine.requireImages(in: images, canDownload: true)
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
      _ = try? snapshot(of: id, known: [waiting], holding: lock, after: .update)
      throw error
    }
    return (refusal, try snapshot(of: id, known: [waiting], holding: lock, after: .update))
  }

  /// Runs `update --revert`, with Android stopped. It holds the instance's own lock. `defaults`
  /// holds the sharing choices that a change of disks suspends.
  public func revert(_ id: UUID, automatic: Bool, current: Int, defaults: UserDefaults = .standard) throws
    -> (refusal: EngineRefusal?, after: InstanceSnapshot)
  {
    let folder = store.directory(id)
    let lock = try InstanceLock(folder: folder)
    defer { withExtendedLifetime(lock) {} }
    let before = try snapshot(of: id, holding: lock)
    guard !before.inUse else { throw InstanceStore.engineBusy }
    if let problem = InstanceText.cannotStart(before.state.kind, leftover: before.state.leftover) {
      throw PlayerError(problem)
    }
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
        if !automatic { restoreSharing = AccessibilityConsent.suspendForRevert(id, defaults: defaults) }
        return try engine.revert(
          instance: folder, key: key, minimumRollback: boot.minimumRollback,
          ifUnstarted: automatic ? current : nil)
      }
    } catch {
      _ = try? snapshot(of: id, holding: lock, after: .revert)
      throw error
    }
    let after = try snapshot(of: id, holding: lock, after: .revert)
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
  /// The answer names its instance, so it never follows a later selection.
  public func adopt(_ answered: InstanceOrigin.Answered) throws {
    var adopting = self
    adopting.images = nil
    adopting.selection = InstanceSelection(id: answered.refused.id)
    guard let tools = try adopting.instanceTools() else { throw answered.refused }
    try tools.adopt(answered)
  }

  /// Check the configured engine even when no instance or image is selected.
  /// The caller passes the row's actual path to the engine.
  package func removalTools() throws -> InstanceTools? {
    var checking = self
    checking.images = nil
    return try checking.checkedFiles(
      bundled: BundledRuntime.current, signing: SystemSignatures(), forRemoval: true
    ).map { try InstanceTools(files: $0) }
  }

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
      missingDisks: selection?.id == id && images == nil ? .refuse : .inspect,
      runningHere: running?.process?.isRunning == true)
  }

  /// Goes back from the update that waits in one instance, with Android stopped.
  /// Call it off the main thread.
  public func goBack(_ id: UUID, automatic: Bool, current: Int) throws
    -> (refusal: EngineRefusal?, after: InstanceSnapshot)
  {
    guard mode == .managed, let tools = try instanceTools() else {
      throw PlayerError(RuntimeLabels.needsSetup)
    }
    return try tools.revert(id, automatic: automatic, current: current)
  }
}
#endif
