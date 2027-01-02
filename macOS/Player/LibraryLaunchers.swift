import AppKit
import AppLaunchers
import PlayerCore
import OSLog
import PlayerWindows

/// Keeps the launchers and icons in step with the apps Android lists.
extension LibraryModel {
  /// The size of an icon in the library, including the margin around its shape.
  static let iconPoints = 84
  private static let ledgerKey = "launcherApps"
  /// macOS allows the change again within moments. Longer than this and
  /// something else is wrong, which the user should hear about.
  private nonisolated static let repairPatience = Duration.seconds(5)

  /// An Emulatte update leaves the old program in every launcher, including
  /// ones pinned to the Dock, so look at them all once. Only one open copy of
  /// Emulatte may do this. Another build would replace them with its own.
  func claimLaunchers() {
    guard session.phase != .stopped || !SessionLock.isTaken else { return }
    if launcherLock == nil, case .mine(let lock) = LauncherLock.claim() { launcherLock = lock }
    guard launcherLock != nil else { return }
    launcherUpkeep.begin()
  }

  private nonisolated static func repairLaunchers(_ permit: LauncherUpkeep.Permit) {
    guard let program = try? AppLauncher.program else { return }
    // These could open any instance, so none of them is worth repairing.
    let sweep = AppLauncher.trashUnbound(
      in: PlayerPaths.launchers, isWanted: { permit.isValid }
    ) { bundleID, appID in
      try Self.forgetPlacement(
        appID: appID, bundleID: bundleID, isCurrent: { permit.isValid })
    }
    if !sweep.left.isEmpty {
      let names = sweep.left.map(\.lastPathComponent).sorted().joined(separator: ", ")
      // The names are app names, so only the count is public.
      Logger(subsystem: PlayerPaths.identifier, category: "launchers")
        .notice(
          """
          Left \(sweep.left.count, privacy: .public) items alone in the launcher folder: \
          \(names, privacy: .private)
          """)
    }
    guard permit.isValid else { return }
    let mac = MacAppNames.installed(
      launchers: PlayerPaths.launchers, isWanted: { permit.isValid })
    guard permit.isValid else { return }
    if !mac.isComplete {
      Logger(subsystem: PlayerPaths.identifier, category: "launchers")
        .notice("Could not look at every Mac app in time. Launchers keep their names for now.")
    }
    AppLauncher.repairAll(
      in: PlayerPaths.launchers, executable: program, mac: mac, isWanted: { permit.isValid })
      .forEach(AppLauncher.announce)
  }

  /// A finished task keeps its icon until the app changes.
  func icon(for app: GuestApp) async -> LauncherIconCache.Rendered? {
    guard let record = session.record else { return nil }
    let package = app.package
    let owner = session.launcherOwner
    return await iconResults.value(
      for: package, version: app.versionCode, keep: { icons[package] = $0.preview }
    ) { [self] in
      if installed == nil { await findNames(for: owner) }
      guard !Task.isCancelled, record.id == session.record?.id, session.ready,
        let icon = try? await record.guest.icon(
          package: package, size: AndroidIcon.requestedPixels),
        !Task.isCancelled, record.id == session.record?.id,
        let rendered = try? await iconCache.render(
          AndroidIcon(png: icon.png, adaptive: icon.adaptive), package: package,
          version: app.versionCode,
          badge: installed?.launchers.sharesPackage(package, of: owner) == true ? owner : nil),
        record.id == session.record?.id
      else { return nil }
      return rendered
    }
  }

  /// Launcher work waits for locks, `codesign` and Security's own threads. On
  /// Swift's fixed pool of threads, enough of it at once would never finish.
  nonisolated private static func offPool<Value: Sendable>(
    _ work: @escaping @Sendable () throws -> Value
  ) async throws -> Value {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(with: Result { try work() })
      }
    }
  }

  private func findNames(for owner: LauncherOwner) async {
    let found = try? await Self.offPool {
      let instance =
        switch owner {
        case .instance(let id): InstanceStore().shownName(of: id)
        case .attached: "Running engine"
        }
      return (
        MacAppNames.installed(launchers: PlayerPaths.launchers),
        (launchers: AppLauncher.installed(in: PlayerPaths.launchers), instance: instance)
      )
    }
    // Android can stop meanwhile, and another instance start.
    guard session.record != nil, owner == session.launcherOwner else { return }
    macNames = found?.0
    installed = found?.1
  }

  func launcherApp(_ app: GuestApp) -> LauncherApp { launcherApp(app, owner: session.launcherOwner) }

  private func launcherApp(_ app: GuestApp, owner: LauncherOwner) -> LauncherApp {
    let named = LauncherApp(app, owner: owner).compared(with: macNames ?? .none)
    guard let installed else { return named }
    return installed.launchers.naming(named, instance: installed.instance)
  }

  /// Checks or rebuilds the launcher, and returns the bundle that passed.
  func makeLauncher(
    _ app: GuestApp, icon: LauncherIconCache.Rendered?, task: Task<Void, Never>
  ) async throws -> URL {
    let owner = session.launcherOwner
    if installed == nil { await findNames(for: owner) }
    try Task.checkCancellation()
    // Another instance's names and launchers must never mix with this app.
    guard session.record != nil, owner == session.launcherOwner else { throw CancellationError() }
    let named = launcherApp(app, owner: owner)
    return try await makeLauncher(named, icns: icon?.icns(for: named), task: task)
  }

  private func makeLauncher(
    _ named: LauncherApp, icns: Data?, isAutomatic: Bool = false, task: Task<Void, Never>
  ) async throws -> URL {
    try await Self.offPool {
      let launcher = try AppLauncher.make(
        in: PlayerPaths.launchers, executable: AppLauncher.program, app: named, icns: icns,
        isAutomatic: isAutomatic, isCurrent: { !task.isCancelled })
      if launcher.changed { AppLauncher.announce(launcher.url) }
      return launcher.url
    }
  }

  func resumeLauncherRecheck() {
    launcherRecheck?.resume(
      runningSession: { [weak self] in
        guard let self, self.session.ready else { return nil }
        return self.session.record?.id
      },
      confirm: { [weak self] absent in
        guard let self else { return }
        guard self.installing == nil, self.refreshState != .refreshing else {
          self.launcherRecheck = nil
          return
        }
        self.refresh(reportsFailure: false, confirming: absent)
      })
  }

  /// Makes launchers for Spotlight within the automatic allowance and removes
  /// the launchers of uninstalled apps.
  /// The first list of a session checks them all, and later ones only changes.
  func syncLaunchers(confirming previous: LauncherLedger.IDs? = nil) {
    guard let record = session.record else { return }
    let apps = session.library
    let owner = session.launcherOwner
    // All activities sharing an icon must still belong to this installation.
    let atStart = settled
    // A switch can cancel even the first icon lookup. Save this owner's claim now.
    let previousLedger = Self.launcherLedger
    var ledger: LauncherLedger
    switch previousLedger {
    case .missing: ledger = LauncherLedger()
    case .valid(let saved): ledger = saved
    case .damaged: ledger = LauncherLedger(rebuilding: true)
    }
    let listed = Set(apps.lazy.map { LauncherLedger.ID($0.id) })
    var step = ledger.record(listed, instance: session.instance?.path, confirming: previous)
    let saved = previousLedger.canReplace && saveLedger(ledger)
    if !saved { step = .done }
    let deleted = saved ? ledger.deleted(where: Self.isGone) : []
    if case .remove(let removed, _) = step {
      pendingLauncherRemoval = removed
    } else {
      pendingLauncherRemoval = nil
    }
    launcherRecheck = nil
    syncTask = launcherWork.run { [self, ledger, step] in
      defer {
        if !Task.isCancelled {
          syncTask = nil
          pendingLauncherRemoval = nil
          if case .recheck(let absent) = step, record.id == session.record?.id {
            launcherRecheck = LauncherRecheck(session: record.id, missing: absent)
            resumeLauncherRecheck()
          }
          session.pauseIfIdle()
        }
      }
      guard !Task.isCancelled, record.id == session.record?.id, session.ready else { return }
      if case .remove(let removed, let instance) = step, installing == nil,
        refreshState != .refreshing
      {
        await removeUninstalled(removed, instance: instance, ledger: ledger, record: record)
        guard !Task.isCancelled, record.id == session.record?.id else { return }
      }
      pendingLauncherRemoval = nil
      // Nothing will ever list the apps of an instance that is gone.
      for folder in deleted {
        try? await trashLaunchers(
          of: URL(filePath: folder, directoryHint: .isDirectory),
          // It can be put back while this waits its turn.
          isCurrent: { Self.isGone(folder) })
        guard !Task.isCancelled, record.id == session.record?.id else { return }
      }
      // A Mac app may have arrived since the last list.
      await findNames(for: owner)
      guard !Task.isCancelled, record.id == session.record?.id else { return }
      let named = apps.map { launcherApp($0, owner: owner) }
      guard let (automatic, missing) = try? await Self.offPool({
        let onDisk = AppLauncher.installed(in: PlayerPaths.launchers)
        let existing = Set(named.filter { AppLauncher.exists(for: $0, in: PlayerPaths.launchers) })
        let automatic = LauncherAllowance.automatic(
          in: named, installed: onDisk, hasLauncher: existing.contains)
        return (automatic, automatic.subtracting(existing))
      }), !Task.isCancelled, record.id == session.record?.id else { return }
      // A previously skipped app may now fit, even if its icon hasn't changed.
      var changed = Set(settled.changed(in: named)).union(missing)
      var pendingIcons = PendingLauncherIcons(changed)
      for (app, name) in zip(apps, named) {
        guard changed.remove(name) != nil else { continue }
        let installation = atStart.installation(of: app.package)
        guard installation == settled.installation(of: app.package) else { continue }
        let icon = await icon(for: app)
        guard !Task.isCancelled, record.id == session.record?.id else { return }
        guard installation == settled.installation(of: app.package) else { continue }
        for target in pendingIcons.ready(name, hasIcon: icon != nil) {
          // Opening it from the library makes one.
          guard automatic.contains(target) else {
            if icon != nil { settled.settle(target) }
            continue
          }
          // If this fails, opening the app tries again and reports the reason.
          guard let task = syncTask else { return }
          let launcher = try? await makeLauncher(
            target, icns: icon?.icns(for: target), isAutomatic: true, task: task)
          guard !Task.isCancelled, record.id == session.record?.id else { return }
          guard installation == settled.installation(of: app.package) else { break }
          if icon != nil, launcher != nil { settled.settle(target) }
        }
      }
      let packages = Set(apps.map(\.package))
      icons = icons.filter { packages.contains($0.key) }
      iconResults.keep(packages)
      await iconCache.keep(packages)
    }
  }

  private static var launcherLedger: SavedRecord<LauncherLedger> {
    .launcherLedger(ledgerKey)
  }

  @discardableResult
  private func saveLedger(_ ledger: LauncherLedger) -> Bool {
    guard Self.launcherLedger.canReplace else { return false }
    guard let data = try? SavedRecord<LauncherLedger>.ledgerData(ledger) else {
      reportLargeLedger()
      return false
    }
    UserDefaults.standard.set(data, forKey: Self.ledgerKey)
    return true
  }

  private func reportLargeLedger() {
    error = LibraryFailure(
      "Couldn’t save the launcher list",
      "The launcher list was too large. Emulatte left your launchers in place. In Finder, choose Go > Go to Folder… and enter ~/Applications/Emulatte to review them.")
  }

  /// Nil if there is none or it is damaged. Unlike `launcherLedger` this never saves
  /// a copy of a damaged one, so it doesn't touch the disk. A list from Android
  /// does that and starts a new ledger.
  private static var readableLedger: LauncherLedger? {
    SavedRecord<LauncherLedger>.readableLedger(ledgerKey)
  }

  nonisolated static func forgetPlacement(
    appID: String, bundleID: String, defaults own: UserDefaults? = nil,
    isCurrent: () -> Bool = { true }
  ) throws {
    guard let defaults = own ?? UserDefaults(suiteName: bundleID) else {
      throw CocoaError(.fileReadUnknown)
    }
    try WindowPlacementStore.forget(
      appID: appID, bundleID: bundleID, support: PlayerPaths.support, defaults: defaults,
      isCurrent: isCurrent
    ) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
  }

  /// Only a folder that is certainly not there. One that can't be looked at stays.
  private nonisolated static func isGone(_ folder: String) -> Bool {
    let store = InstanceStore()
    guard let id = UUID(uuidString: URL(filePath: folder).lastPathComponent),
      store.directory(id).path == folder
    else { return false }
    return !store.exists(id)
  }

  private nonisolated static func owner(of folder: String) -> LauncherOwner? {
    UUID(uuidString: URL(filePath: folder).lastPathComponent).map { .instance($0) }
  }

  /// The manager holds Launchers.lock and lets nothing start from this instance
  /// until the ledger and window placements are settled.
  func trashLaunchers(
    of folder: URL, isCurrent: @escaping @Sendable () -> Bool = { true }
  ) async throws {
    let saved = Self.launcherLedger
    if case .missing = saved { return }
    guard let ledger = saved.value, ledger.canCleanUp(folder.path) else {
      // Only explicit removal shows this warning. Quit doesn't wait for a scan.
      guard session.removingInstance, session.onTermination == nil, !session.quitPending else { return }
      if let owner = Self.owner(of: folder.path) {
        let absent = await ownershipScan.run { wanted in
          AppLauncher.confirmsAbsence(of: owner, in: PlayerPaths.launchers, isWanted: wanted)
        }
        if absent || session.onTermination != nil || session.quitPending { return }
      }
      throw PlayerError(
        "The Android instance is in the Trash. Emulatte couldn’t tell which launchers to remove. Review them in this folder.\n\n~/Applications/Emulatte")
    }
    let (updated, complete, isGone) = try await Self.offPool {
      var updated = ledger
      let complete = updated.forget(instance: folder.path) { id in
        try Self.trashLauncher(id, of: folder.path, isCurrent: isCurrent)
      }
      return (updated, complete, isCurrent())
    }
    // Another list can have arrived for the instance that runs, or for this one
    // if it is back.
    guard var latest = Self.launcherLedger.value else { return }
    if isGone { latest.adopt(folder.path, from: updated, since: ledger) }
    saveLedger(latest)
    if !complete { throw PlayerError(LauncherText.leftover) }
  }

  private nonisolated static func trashLauncher(
    _ id: String, of folder: String, isCurrent: () -> Bool
  ) throws {
    let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
    guard parts.count == 2, let owner = owner(of: folder) else { return }
    let launcher = try AppLauncher.trash(
      owner: owner, package: parts[0], activity: parts[1], in: PlayerPaths.launchers,
      isCurrent: isCurrent)
    try forgetPlacement(
      appID: launcher.appID, bundleID: launcher.bundleID, isCurrent: isCurrent)
  }

  /// Only the copy that looks after the launchers may touch them. This doesn't
  /// look at the disk, which can stall.
  var mayHaveLauncherCleanup: Bool {
    guard launcherLock != nil, let ledger = Self.readableLedger else { return false }
    return LauncherCleanup.mayBeNeeded(ledger)
  }

  /// Leftovers from an instance that is gone. Android may never run again to list
  /// its apps, so the app also tries when it opens and when it quits.
  func retryLauncherCleanup(within limit: Duration? = nil) async {
    guard launcherLock != nil, !session.removingAllData else { return }
    await launcherCleanup.run(
      within: limit, latest: { Self.readableLedger ?? LauncherLedger() },
      LauncherCleanup.Work(
        isDeleted: { Self.isGone($0) },
        remove: { folder, id, isWanted in
          try Self.trashLauncher(id, of: folder, isCurrent: {
            isWanted() && Self.isGone(folder) && isWanted()
          })
        },
        keep: { [weak self] gone, updated, snapshot in
          do {
            // Not `saveLedger`, which can copy a damaged one to the disk first. This
            // also runs while the app quits.
            try SavedRecord<LauncherLedger>.updateReadableLedger(Self.ledgerKey) { latest in
              // One that runs again has its claims from Android.
              for instance in gone where instance != self?.session.instance?.path {
                latest.adopt(instance, from: updated, since: snapshot)
              }
            }
          } catch {
            self?.reportLargeLedger()
          }
        }))
  }

  var hasLauncherWork: Bool { launcherUpkeep.isRunning || launcherCleanup.isRunning }

  /// One run after the app opened. The clean-up goes first, because the repair
  /// would rebuild what it is about to move.
  func maintainLaunchers(_ permit: LauncherUpkeep.Permit) async {
    await retryLauncherCleanup()
    guard permit.isValid else { return }
    try? await Self.offPool { Self.repairLaunchers(permit) }
  }

  private func removeUninstalled(
    _ removed: LauncherLedger.IDs, instance: String, ledger: LauncherLedger, record: SessionRecord
  ) async {
    guard let task = syncTask, Self.launcherLedger.value == ledger else { return }
    let updated = try? await Self.offPool {
      var updated = ledger
      updated.forget(removed, instance: instance) { id in
        guard !task.isCancelled else { throw CancellationError() }
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let owner = Self.owner(of: instance) else { return }
        try AppLauncher.remove(
          owner: owner, package: parts[0], activity: parts[1], in: PlayerPaths.launchers,
          isCurrent: { !task.isCancelled })
      }
      return updated
    }
    // A new list may have named these apps again while removal was in flight.
    guard let updated, !Task.isCancelled, record.id == session.record?.id else { return }
    guard var latest = Self.launcherLedger.value else { return }
    latest.adopt(instance, from: updated, since: ledger)
    saveLedger(latest)
  }

  /// A launcher whose code is not this copy of Emulatte's never gets a session.
  /// It may only be out of date, so rebuild it and open the new one, but only
  /// once. If that one fails as well, opening it again would never end. The
  /// count starts over when a launcher at the same place passes.
  func replace(_ process: NSRunningApplication, launcher: URL, retry: LauncherRetry) {
    let isFirst = rebuilt.insert(launcher.path).inserted
    Task {
      do {
        process.terminate()
        for attempt in 0..<60 where !process.isTerminated {
          if attempt == 30 { process.forceTerminate() }
          try await Task.sleep(for: .milliseconds(100))
        }
        let fresh = try await Self.offPool {
          let fresh = try AppLauncher.repair(
            launcher, in: PlayerPaths.launchers, executable: AppLauncher.program,
            patience: Self.repairPatience)
          if let fresh, fresh.changed { AppLauncher.announce(fresh.url) }
          return fresh
        }
        guard let arguments = retry.arguments(current: session.record?.id) else { return }
        guard isFirst, process.isTerminated, let fresh else {
          throw PlayerError(
            "Emulatte refused a launcher that does not match its own. In Emulatte, click Applications in the sidebar, then double-click the app.")
        }
        let launch = NSWorkspace.OpenConfiguration()
        launch.arguments = arguments
        _ = try await NSWorkspace.shared.openApplication(at: fresh.url, configuration: launch)
      } catch {
        self.error = LibraryFailure(
          "Couldn’t reopen the app launcher", error.localizedDescription, recovery: .page(.apps))
        bringForward?()
      }
    }
  }
}

extension LauncherComponent {
  /// A launcher can outlive its label and version, but never its component.
  func listed(in apps: [GuestApp]) -> GuestApp? {
    apps.first { $0.id == self }
  }
}

extension LauncherApp {
  init(_ app: GuestApp, owner: LauncherOwner) {
    self.init(
      owner: owner, package: app.package, activity: app.activity, label: app.label, category: app.category,
      versionName: app.versionName, versionCode: app.versionCode)
  }
}
