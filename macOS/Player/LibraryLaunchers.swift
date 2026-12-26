import AppKit
import AppLaunchers
import PlayerCore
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
    guard !repairedLaunchers, session.phase != .stopped || !SessionLock.isTaken else { return }
    if launcherLock == nil, case .mine(let lock) = LauncherLock.claim() { launcherLock = lock }
    guard launcherLock != nil else { return }
    repairedLaunchers = true
    repairingLaunchers = true
    DispatchQueue.global(qos: .utility).async { [self] in
      defer { DispatchQueue.main.async { self.repairingLaunchers = false } }
      guard let program = try? AppLauncher.program else { return }
      let mac = MacAppNames.installed(launchers: PlayerPaths.launchers)
      AppLauncher.repairAll(in: PlayerPaths.launchers, executable: program, mac: mac)
        .forEach(AppLauncher.announce)
    }
  }

  /// A finished task keeps its icon until the app changes.
  func icon(for app: GuestApp) async -> LauncherIconCache.Rendered? {
    guard let record = session.record else { return nil }
    let package = app.package
    return await iconResults.value(
      for: package, version: app.versionCode, keep: { icons[package] = $0.preview }
    ) { [self] in
      guard !Task.isCancelled, record.id == session.record?.id, session.ready,
        let icon = try? await record.guest.icon(
          package: package, size: AndroidIcon.requestedPixels),
        !Task.isCancelled, record.id == session.record?.id,
        let rendered = try? await iconCache.render(
          AndroidIcon(png: icon.png, adaptive: icon.adaptive), package: package,
          version: app.versionCode),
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

  private func findMacNames() async {
    macNames = try? await Self.offPool {
      MacAppNames.installed(launchers: PlayerPaths.launchers)
    }
  }

  func launcherApp(_ app: GuestApp) -> LauncherApp {
    LauncherApp(app).compared(with: macNames ?? .none)
  }

  /// Checks or rebuilds the launcher, and returns the bundle that passed.
  func makeLauncher(_ app: GuestApp, icns: Data?, task: Task<Void, Never>) async throws -> URL {
    if macNames == nil { await findMacNames() }
    try Task.checkCancellation()
    return try await makeLauncher(launcherApp(app), icns: icns, task: task)
  }

  private func makeLauncher(
    _ named: LauncherApp, icns: Data?, task: Task<Void, Never>
  ) async throws -> URL {
    try await Self.offPool {
      let launcher = try AppLauncher.make(
        in: PlayerPaths.launchers, executable: AppLauncher.program, app: named, icns: icns,
        isCurrent: { !task.isCancelled })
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
  func syncLaunchers(confirming previous: Set<String>? = nil) {
    guard let record = session.record else { return }
    let apps = session.library
    // A switch can cancel even the first icon lookup. Save this owner's claim now.
    let previousLedger = Self.launcherLedger
    var ledger: LauncherLedger
    switch previousLedger {
    case .missing: ledger = LauncherLedger()
    case .valid(let saved): ledger = saved
    case .damaged: ledger = LauncherLedger(rebuilding: true)
    }
    var step = ledger.record(
      Set(apps.map(\.id)), instance: session.instance?.path, confirming: previous
    ) { !FileManager.default.fileExists(atPath: $0) }
    if !previousLedger.canReplace || !saveLedger(ledger) { step = .done }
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
      if ledger.needsInventory {
        _ = await finishRecovery(ledger)
        guard !Task.isCancelled, record.id == session.record?.id else { return }
      }
      if case .remove(let removed, let instance) = step, installing == nil,
        refreshState != .refreshing
      {
        await removeUninstalled(removed, instance: instance, ledger: ledger, record: record)
        guard !Task.isCancelled, record.id == session.record?.id else { return }
      }
      pendingLauncherRemoval = nil
      // A Mac app may have arrived since the last list.
      await findMacNames()
      guard !Task.isCancelled, record.id == session.record?.id else { return }
      let named = apps.map { launcherApp($0) }
      guard let (automatic, missing) = try? await Self.offPool({
        let existing = Set(named.filter { AppLauncher.exists(for: $0, in: PlayerPaths.launchers) })
        let automatic = LauncherAllowance.automatic(in: named, hasLauncher: existing.contains)
        return (automatic, automatic.subtracting(existing))
      }), !Task.isCancelled, record.id == session.record?.id else { return }
      // A previously skipped app may now fit, even if its icon hasn't changed.
      var changed = Set(settled.changed(in: named)).union(missing)
      for (app, name) in zip(apps, named) {
        guard changed.remove(name) != nil else { continue }
        let installation = settled.installation(of: app.package)
        let icon = await icon(for: app)
        guard !Task.isCancelled, record.id == session.record?.id else { return }
        guard installation == settled.installation(of: app.package) else { continue }
        // Opening it from the library makes one.
        guard automatic.contains(name) else {
          if icon != nil { settled.settle(name) }
          continue
        }
        // If this fails, opening the app tries again and reports the reason.
        guard let task = syncTask else { return }
        let launcher = try? await makeLauncher(name, icns: icon?.icns, task: task)
        guard !Task.isCancelled else { return }
        guard installation == settled.installation(of: app.package) else { continue }
        if icon != nil, launcher != nil { settled.settle(name) }
      }
      let packages = Set(apps.map(\.package))
      icons = icons.filter { packages.contains($0.key) }
      iconResults.keep(packages)
      await iconCache.keep(packages)
    }
  }

  private static var launcherLedger: SavedRecord<LauncherLedger> {
    .launcherLedger(ledgerKey, requiresAttached: RuntimeLabels.current.development)
  }

  private func finishRecovery(_ ledger: LauncherLedger) async -> LauncherLedger? {
    guard ledger.needsInventory else { return ledger }
    let settings = session.settings
    guard let owners = try? await Self.offPool({
      try settings.launcherOwners(listed: ledger.listedOwners)
    }), !Task.isCancelled, Self.launcherLedger.value == ledger else { return nil }
    var updated = ledger
    updated.finishRecovery(managed: owners, requiresAttached: RuntimeLabels.current.development)
    guard !updated.needsInventory, saveLedger(updated) else { return nil }
    return updated
  }

  @discardableResult
  private func saveLedger(_ ledger: LauncherLedger) -> Bool {
    guard Self.launcherLedger.canReplace else { return false }
    guard let data = try? SavedRecord<LauncherLedger>.ledgerData(ledger) else {
      error = LibraryFailure(
        "Couldn’t save the launcher list",
        "The launcher list was too large. Emulatte left your launchers in place. In Finder, choose Go > Go to Folder… and enter ~/Applications/Emulatte to review them.")
      return false
    }
    UserDefaults.standard.set(data, forKey: Self.ledgerKey)
    return true
  }

  /// The manager holds Launchers.lock and prevents starts until the ledger
  /// and window placements are settled. Shared launchers keep both copies.
  func trashLaunchers(of folder: URL) async throws {
    let saved = Self.launcherLedger
    if case .missing = saved { return }
    guard let original = saved.value, let ledger = await finishRecovery(original),
      !original.needsInventory || ledger.listedOwners.contains(folder.path)
    else {
      throw PlayerError(
        "The Android instance is in the Trash. Emulatte couldn’t tell which launchers to remove. Review them in ~/Applications/Emulatte.")
    }
    let (updated, complete) = try await Self.offPool {
      var updated = ledger
      let complete = updated.forget(instance: folder.path) { id in
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let launcher = try AppLauncher.trash(
          package: parts[0], activity: parts[1], in: PlayerPaths.launchers)
        guard let defaults = UserDefaults(suiteName: launcher.bundleID) else {
          throw CocoaError(.fileReadUnknown)
        }
        try WindowPlacementStore.forget(
          appID: launcher.appID, bundleID: launcher.bundleID, support: PlayerPaths.support,
          defaults: defaults
        ) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
      }
      return (updated, complete)
    }
    if Self.launcherLedger.value == ledger { saveLedger(updated) }
    if !complete {
      throw PlayerError("The Android instance is in the Trash. Emulatte couldn’t move all its app launchers or window positions to the Trash.")
    }
  }

  private func removeUninstalled(
    _ removed: Set<String>, instance: String, ledger: LauncherLedger, record: SessionRecord
  ) async {
    guard let task = syncTask, Self.launcherLedger.value == ledger else { return }
    let updated = try? await Self.offPool {
      var updated = ledger
      updated.forget(removed, instance: instance) { id in
        guard !task.isCancelled else { throw CancellationError() }
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        try AppLauncher.remove(
          package: parts[0], activity: parts[1], in: PlayerPaths.launchers,
          isCurrent: { !task.isCancelled })
      }
      return updated
    }
    // A new list may have claimed these launchers while removal was in flight.
    guard let updated, !Task.isCancelled, record.id == session.record?.id else { return }
    if Self.launcherLedger.value == ledger { saveLedger(updated) }
  }

  /// A launcher whose code is not this copy of Emulatte's never gets a session.
  /// It may only be out of date, so rebuild it and open the new one, but only
  /// once. If that one fails as well, opening it again would never end. The
  /// count starts over when a launcher at the same place passes.
  func replace(_ process: NSRunningApplication, launcher: URL) {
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
        guard isFirst, process.isTerminated, let fresh else {
          throw PlayerError(
            "Emulatte refused a launcher that does not match its own. In Emulatte, click Applications in the sidebar, then double-click the app.")
        }
        _ = try await NSWorkspace.shared.openApplication(
          at: fresh.url, configuration: NSWorkspace.OpenConfiguration())
      } catch {
        self.error = LibraryFailure(
          "Couldn’t reopen the app launcher", error.localizedDescription, recovery: .page(.apps))
        bringForward?()
      }
    }
  }
}

extension LauncherApp {
  init(_ app: GuestApp) {
    self.init(
      package: app.package, activity: app.activity, label: app.label, category: app.category,
      versionName: app.versionName, versionCode: app.versionCode)
  }
}
