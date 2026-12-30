import APKInspector
import AccessibilityBridge
import AppKit
import AppLaunchers
import Combine
import EngineClient
import PlayerCore
import UniformTypeIdentifiers

enum LibraryPage: String, CaseIterable, Identifiable {
  case apps = "Applications"
  case packages = "Installer"
  case sharing = "Sharing"
  case runtime = "Android Runtime"

  var id: String { rawValue }
  var symbol: String {
    switch self {
    case .apps: "square.grid.2x2"
    case .packages: "shippingbox"
    case .sharing: "square.and.arrow.up.on.square"
    case .runtime: "cpu"
    }
  }
}

struct LibraryFailure: Equatable {
  enum Recovery: Equatable {
    case page(LibraryPage)
    case reveal(FolderRecoveryLocation)
    case system
    case refresh
  }

  let title: String
  let message: String
  let recovery: Recovery?

  init(_ title: String, _ message: String, recovery: Recovery? = nil) {
    self.title = title
    self.message = message
    self.recovery = recovery
  }
}

@MainActor
final class LibraryModel: ObservableObject {
  enum RefreshState { case idle, refreshing, failed }

  let session = RuntimeManager()
  let notifications = NotificationRelay()
  @Published private(set) var transfers = FileTransfers()
  let fileTasks: QuitTasks
  let sharedFolder: SharedFolder
  @Published var appManagement = AppManagement()
  @Published var focusSearch = false
  @Published var page: LibraryPage? = .apps
  @Published var packages: [PackageItem] = []
  @Published var selectedPackage: UUID?
  private var reportedLargeLibrary = false
  @Published private(set) var refreshState: RefreshState = .idle
  private var installerInstance: UUID?
  var showsInstallResult: Bool {
    if session.record != nil { return true }
    return session.settings.mode == .managed && installerInstance != nil
      && installerInstance == session.settings.selection?.id
  }
  @Published private(set) var installing: UUID? { didSet { activationChanged?() } }
  @Published private(set) var gameDataBytes: UInt64? {
    didSet { if oldValue == nil && gameDataBytes != nil { activationChanged?() } }
  }
  @Published private(set) var installWait: InstallWait?
  private var installPresentation: UUID?
  private var installActivation: AnyCancellable?
  @Published private(set) var opening: Set<GuestApp.ID> = []
  @Published var icons: [String: CGImage] = [:]
  @Published private(set) var changingLogin = false
  @Published var error: LibraryFailure?
  @Published private var fileWarnings: [(failure: LibraryFailure, sharedSave: Bool)] = []
  var bringForward: (() -> Void)?
  private var notificationWatch: AnyCancellable?
  weak var libraryWindow: NSWindow?
  @Published private(set) var accessibilitySession: AccessibilitySession?
  var activationChanged: (() -> Void)?
  private var systemDisplay: DisplayWindow? { didSet { activationChanged?() } }
  private var systemPresentation = UUID()
  private var installTask: Task<Void, Never>?
  private(set) var refreshTask: Task<Void, Never>?
  private var launchTasks: [GuestApp: Task<Void, Never>] = [:]
  // LibraryLaunchers.swift looks after these.
  var syncTask: Task<Void, Never>?
  var launcherRecheck: LauncherRecheck?
  var pendingLauncherRemoval: LauncherLedger.IDs?
  let launcherWork = LatestTask()
  let iconResults = NewestResults<String, LauncherIconCache.Rendered>()
  /// Launchers rebuilt after a failed check, until one there passes.
  var rebuilt: Set<String> = []
  var launcherLock: LauncherLock?
  private(set) lazy var launcherUpkeep = LauncherUpkeep { [weak self] permit in
    await self?.maintainLaunchers(permit)
  }
  let launcherCleanup = LauncherCleanup()
  let ownershipScan = LauncherOwnershipScan()
  /// Looked up again with every list of apps.
  var macNames: MacAppNames?
  /// Read with the Mac names, with the name of the instance that runs.
  var installed: (launchers: InstalledLaunchers, instance: String)?
  var settled = SettledLaunchers()
  private(set) var iconCache = LauncherIconCache(previewPixels: 2 * LibraryModel.iconPoints)

  init(lock: LauncherLock?) {
    let files = QuitTasks()
    fileTasks = files
    sharedFolder = SharedFolder(tasks: files)
    launcherLock = lock
    sharedFolder.onSaveWarning = { [weak self] save in
      guard let self else { return }
      var message = save.message
      if let location = save.location {
        sharedFolder.remember(location, for: save.file)
        message += "\n\nYou can find this path in Sharing under Temporary save locations."
      }
      reportFileWarning(
        LibraryFailure(
          save.title, message, recovery: save.location.map(LibraryFailure.Recovery.reveal)),
        sharedSave: true)
    }
    session.hasSystemWindow = { [weak self] in self?.systemDisplay != nil }
    session.canPauseWhenIdle = { [weak self] in
      guard let self else { return false }
      return self.installing == nil && self.refreshTask == nil
        && self.opening.isEmpty && !self.transfers.busy && !self.sharedFolder.active
        && self.syncTask == nil && self.appManagement.tasks.isEmpty
    }
    session.installing = { [weak self] in
      guard let self, self.installing != nil else { return nil }
      return self.gameDataBytes == nil ? .app : .gameData
    }
    session.transferring = { [weak self] in self?.transfers.copying == true }
    session.mirrorsNotifications = { [weak self] in self?.notifications.enabled == true }
    notificationWatch = notifications.$enabled.removeDuplicates().sink { [weak self] _ in
      // Published sends the new value before the property changes.
      Task { @MainActor in self?.session.pauseIfIdle() }
    }
    session.onShowSystem = { [weak self] in
      self?.openSystem()
      NSApp.activate()
    }
    session.onPause = { [weak self] paused in
      self?.systemDisplay?.setPaused(paused)
      self?.notifications.setPaused(paused)
      self?.accessibilitySession?.setPaused(paused)
      guard let self else { return }
      if paused {
        self.pauseRefresh(sessionID: self.session.record?.id)
      } else if self.appManagement.refreshOnResume {
        self.appManagement.refreshOnResume = false
        self.refresh()
      } else {
        self.resumeLauncherRecheck()
      }
    }
    session.onReady = { [weak self] record in
      guard let self else { return }
      self.packages.reconnectInstaller(from: self.installerInstance, to: record.instance)
      self.installerInstance = record.instance
      // A cancelled copy can still be finishing. Keep its status only until the next session.
      self.transfers = FileTransfers()
      // The copy that had them may have quit since this one opened.
      self.claimLaunchers()
      // An Android System window opened during startup can ask for surfaces now.
      self.systemDisplay?.sessionPublished(record.id)
      // Before the guard below, so that an attached guest gets it too.
      self.accessibilitySession?.stop()
      let managed = self.session.runningInstanceID
      self.accessibilitySession = AccessibilitySession(record: record, managedInstance: managed) {
        [weak self] in
        self?.configure()
        return self?.libraryWindow
      }
      self.syncLaunchers()
      guard self.session.ownsEngine else { return }
      self.notifications.connect(record, instance: self.session.instance)
    }
    session.onStop = { [weak self] in
      self?.launcherRecheck = nil
      self?.pendingLauncherRemoval = nil
      self?.appManagement.disconnect()
      self?.notifications.disconnect()
      self?.accessibilitySession?.stop()
      self?.accessibilitySession = nil
      self?.transfers.disconnect()
      self?.sharedFolder.disconnect()
      self?.systemDisplay?.close()
      self?.systemDisplay = nil
      self?.installTask?.cancel()
      self?.refreshTask?.cancel()
      self?.refreshTask = nil
      self?.refreshState = .idle
      if let self {
        for task in self.launchTasks.values { task.cancel() }
      }
      self?.launchTasks.removeAll()
      self?.syncTask?.cancel()
      self?.syncTask = nil
      self?.iconResults.removeAll()
      // A render already in progress can only write to the old cache.
      self?.iconCache = LauncherIconCache(previewPixels: 2 * Self.iconPoints)
      self?.settled = SettledLaunchers()
      self?.installed = nil
      self?.opening.removeAll()
      self?.icons.removeAll()
      if let self {
        for i in self.packages.indices {
          let item = self.packages[i]
          self.packages[i].lastCopy = nil
          self.packages[i].result = item.result.disconnected(
            installing: item.id == self.installing, copyingGameData: self.gameDataBytes != nil)
        }
        self.clearInstall()
      }
    }
    session.onShowLibrary = { [weak self] in self?.configure() }
    session.onRejectedLauncher = { [weak self] process, launcher, retry in
      self?.replace(process, launcher: launcher, retry: retry)
    }
    session.onAcceptedLauncher = { [weak self] launcher in
      self?.rebuilt.remove(launcher.path)
    }
    claimLaunchers()
  }

  var canChangeKeepReady: Bool {
    session.settings.mode == .managed || session.background.keepReady
  }

  func setKeepReady(_ enabled: Bool) {
    let background = session.background
    guard canChangeKeepReady, background.keepReady != enabled else { return }
    objectWillChange.send()
    background.keepReady = enabled
    if enabled && !session.settings.isConfigured { configure() }
    background.handle(enabled ? .prepare : .activityChanged, session: session)
  }

  func setLogin(_ enabled: Bool) {
    guard !changingLogin, !session.removingAllData else { return }
    changingLogin = true
    Task {
      await BackgroundLogin.setEnabled(enabled)
      changingLogin = false
    }
  }

  // A cancelled transfer or share can finish after the next session starts.
  // Keep each path until the person has dismissed its warning.
  var failures: [LibraryFailure] {
    [error, fileWarnings.first?.failure].compactMap { $0 }
  }

  var hasSharedSaveWarning: Bool { fileWarnings.contains { $0.sharedSave } }

  func reportUnfinishedFile(_ message: String) {
    reportFileWarning(LibraryFailure("Emulatte couldn’t delete an unfinished file", message))
  }

  func revealFromWarning(_ location: FolderRecoveryLocation) async {
    guard await !sharedFolder.reveal(location),
      let save = sharedFolder.saves.first(where: { $0.id == location.id })
    else { return }
    reportFileWarning(
      LibraryFailure(
        "Emulatte couldn’t verify the temporary location",
        """
        The item saved for “\(save.sharedPath)” may have moved or been removed.

        \(location.url.path)
        """,
        recovery: .page(.sharing)),
      sharedSave: true)
  }

  private func reportFileWarning(_ failure: LibraryFailure, sharedSave: Bool = false) {
    fileWarnings.append((failure, sharedSave))
    bringForward?()
  }

  func dismissFailure(_ failure: LibraryFailure) {
    if error == failure {
      error = nil
    } else if fileWarnings.first?.failure == failure {
      fileWarnings.removeFirst()
    }
  }

  func configure() {
    page = .runtime
    bringForward?()
  }

  func choosePackages() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = ["apk", "apks", "apkm", "xapk", "obb"].compactMap {
      UTType(filenameExtension: $0)
    }
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.prompt = "Inspect"
    panel.begin { [weak self] result in
      if result == .OK { self?.inspect(panel.urls) }
    }
  }

  func inspect(_ urls: [URL]) {
    let files = urls.filter(\.isFileURL)
    guard let url = files.first else { return }
    let pending = PackageItem(url: url)
    packages.append(pending)
    selectedPackage = pending.id
    page = .packages
    bringForward?()
    let sdk = session.sdk
    Task {
      let results = await Task.detached(priority: .userInitiated) {
        PackageArchive.inspectBatch(files, guestSDK: sdk)
      }.value
      guard let index = packages.firstIndex(where: { $0.id == pending.id }) else { return }
      let items = results.map { url, result in
        PackageItem(url: url, inspection: result, sdk: sdk)
      }
      packages.replaceSubrange(index...index, with: items)
      if selectedPackage == pending.id { selectedPackage = items.first?.id ?? packages.first?.id }
    }
  }

  func reinspect(_ item: PackageItem, sdk: Int) async {
    let updated = await Task.detached(priority: .userInitiated) {
      item.reinspected(forSDK: sdk)
    }.value
    guard !Task.isCancelled, session.sdk == sdk,
      let index = packages.firstIndex(where: { $0.id == item.id }),
      packages[index].needsInspection(forSDK: sdk)
    else { return }
    packages[index] = updated
  }

  func remove(_ id: UUID) {
    guard installing != id else { return }
    packages.removeAll { $0.id == id }
    if selectedPackage == id { selectedPackage = packages.first?.id }
  }

  func start() {
    if session.canResume {
      session.togglePauseByHand()
    } else if session.settings.isConfigured {
      session.start(mayAsk: true)
    } else {
      configure()
    }
  }

  func showSystem() throws {
    guard let runtime = session.runtime, let route = session.route, session.hasControl else {
      throw PlayerError("Android System isn’t ready. Wait a moment and try again.")
    }
    systemPresentation = UUID()
    if let systemDisplay, !systemDisplay.isClosing {
      session.wakeSystemWindow()
      systemDisplay.show()
      return
    }
    let controller = DisplayWindow(
      runtime: runtime, route: route, control: try EngineControl(route: route), managed: session.ownsEngine, title: "Android System")
    controller.onVisibilityChange = { [weak self, weak controller] state in
      guard let self, self.systemDisplay === controller, let wait = self.installWait,
        wait.window != state
      else { return }
      self.installWait?.window = state
    }
    controller.onClose = { [weak self, weak controller] in
      guard let self, self.systemDisplay === controller else { return }
      self.systemDisplay = nil
      self.installWait?.window = .closed
      // This is where people uninstall apps, so look for changes.
      if self.session.ready, self.installing == nil { self.refresh(reportsFailure: false) }
      self.session.pauseIfIdle()
    }
    systemDisplay = controller
    if let record = session.record { controller.sessionPublished(record.id) }
    session.wakeSystemWindow()
    controller.setPaused(session.phase == .paused)
    controller.show()
  }

  func openSystem() {
    do { try showSystem() } catch {
      self.error = LibraryFailure(
        "Couldn’t open Android System", session.connectionFailure(error), recovery: .page(.runtime))
      bringForward?()
    }
  }

  func install(_ id: UUID, reviewed archive: PackageArchive) {
    guard let index = packages.firstIndex(where: { $0.id == id }) else { return }
    let item = packages[index]
    let sdk = session.sdk
    guard installing == nil, let record = session.record, session.ready,
      item.canInstall(archive, forSDK: sdk)
    else { return }
    installing = item.id
    let attempt = InstallWait()
    installWait = attempt
    let supported = session.supportsInstallPrompt
    let prompt = GuestClient.InstallPrompt(supported: supported) { [weak self] in
      Task { @MainActor in
        guard let self, self.installWait?.id == attempt.id, self.gameDataBytes == nil,
          self.session.record?.id == record.id, self.installTask?.isCancelled == false
        else { return }
        switch self.installWait?.begin(confirmedPrompt: supported, active: NSApp.isActive) {
        case .raise: self.raiseInstallWindow()
        case .notify:
          self.installActivation = NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification, object: NSApp)
            .sink { [weak self] _ in
              guard let self, NSApp.isActive, self.installWait?.id == attempt.id,
                self.installTask?.isCancelled == false, self.gameDataBytes == nil,
                self.session.record?.id == record.id, self.installWait?.becameActive() == .raise
              else { return }
              self.raiseInstallWindow()
            }
          _ = NSApp.requestUserAttention(.informationalRequest)
        default: break
        }
      }
    }
    installTask = Task {
      defer {
        // A cancelled transfer can finish after another instance starts.
        if installWait?.id == attempt.id {
          clearInstall()
          session.pauseIfIdle()
        }
      }
      guard session.record?.id == record.id, session.sdk == sdk,
        packages.contains(where: { $0.id == id && $0.archive === archive })
      else { return }
      let result: InstallResult
      do {
        try await record.guest.install(
          archive, guestSDK: sdk, resuming: item.lastCopy, prompt: prompt
        ) { bytes in
          Task { @MainActor in
            guard self.installWait?.acceptsProgress(
              bytes, after: self.gameDataBytes, from: attempt.id, task: self.installTask) == true
            else { return }
            if self.gameDataBytes == nil {
              self.packages.confirmAPKs(for: item)
              self.closeInstallWindow()
            }
            self.gameDataBytes = bytes
          }
        }
        result = .installed
      } catch let failure as GameDataFailure {
        // Android confirmed the app even if Cancel interrupted the copy.
        result = .incomplete(failure)
      } catch is CancellationError {
        result = .cancelled
      } catch GuestError.locked {
        result = .locked
      } catch GuestError.installAborted {
        result = .declined
      } catch GuestError.rejected(let reason) {
        result = .rejection(reason)
      } catch is PackageError where !Task.isCancelled {
        result = .unreadablePackage
      } catch {
        result = Task.isCancelled ? .cancelled : .unconfirmed
      }
      guard record.id == session.record?.id else { return }
      if let package = packages.recordInstall(result, for: item.id) {
        packageDidChange(package)
        settled.installed(package)
        iconResults.forget(package)
        icons[package] = nil
      }
      // Android can finish after the reply is lost or the Mac stops waiting.
      // A fresh task can still list the apps when this task has been cancelled.
      if session.ready {
        refresh(reportsFailure: false)
      } else {
        appManagement.refreshOnResume = true
      }
    }
  }

  private func clearInstall() {
    installing = nil
    installTask = nil
    gameDataBytes = nil
    installWait = nil
    closeInstallWindow()
  }

  private func raiseInstallWindow() {
    installActivation = nil
    let alreadyOpen = systemDisplay?.isClosing == false
    openSystem()
    if !alreadyOpen { installPresentation = systemPresentation }
  }

  private func closeInstallWindow() {
    installActivation = nil
    // Leave a window the person opened or reused for another purpose alone.
    if installPresentation == systemPresentation { systemDisplay?.close() }
    installPresentation = nil
  }

  func cancelInstall() { installTask?.cancel() }

  func refresh() { refresh(reportsFailure: true) }

  func pauseRefresh(sessionID: UUID?) {
    let interrupted = refreshTask != nil
    if let refreshTask {
      refreshTask.cancel()
      self.refreshTask = nil
      refreshState = .idle
    }
    if let syncTask, let pendingLauncherRemoval, let sessionID {
      // The delay already elapsed. The immediate recheck also retries any
      // package lookups that were still in flight when Android paused.
      launcherRecheck = LauncherRecheck.interruptRemoval(
        syncTask, session: sessionID, missing: pendingLauncherRemoval)
      self.syncTask = nil
      self.pendingLauncherRemoval = nil
    } else {
      if interrupted, launcherRecheck?.confirming != true {
        appManagement.refreshOnResume = true
      }
      launcherRecheck?.pause()
    }
  }

  func refresh(
    reportsFailure: Bool, confirming missing: LauncherLedger.IDs? = nil,
    read: @escaping @MainActor (RuntimeManager) async throws -> Void = { try await $0.refresh() }
  ) {
    refreshTask?.cancel()
    if missing == nil, launcherRecheck?.confirming == true { launcherRecheck = nil }
    refreshState = .refreshing
    refreshTask = Task {
      defer {
        if !Task.isCancelled {
          refreshTask = nil
          if launcherRecheck?.confirming == true {
            launcherRecheck = nil
          } else if refreshState == .failed {
            // A failed refresh on resume didn't supersede the pending check.
            resumeLauncherRecheck()
          }
          if refreshState == .refreshing { refreshState = .idle }
          session.pauseIfIdle()
        }
      }
      do {
        try Task.checkCancellation()
        try await read(session)
        reportedLargeLibrary = false
        try Task.checkCancellation()
        cancelLaunches { !session.library.contains($0) }
        // Ask Android again for the icons of the apps that changed.
        let launchers = session.library.map { launcherApp($0) }
        for app in settled.changed(in: launchers) {
          iconResults.forget(app.package)
        }
        // A launcher removal can proceed while we check launcherless packages.
        refreshState = .idle
        syncLaunchers(confirming: missing)
        await reconcileReceipts(with: launchers)
      } catch is CancellationError {
        return
      } catch {
        if !Task.isCancelled {
          refreshState = .failed
          if case GuestError.replyTooLarge = error {
            if !reportedLargeLibrary {
              reportedLargeLibrary = true
              self.error = LibraryFailure("Couldn’t refresh Applications", "The app list was too large. Your apps are still listed. Click Refresh to try again.")
            }
          } else if reportsFailure {
            self.error = LibraryFailure(
              "Couldn’t refresh Applications", "Check Android System and try again.", recovery: .system)
          }
        }
      }
    }
  }

  private func reconcileReceipts(with launchers: [LauncherApp]) async {
    // Packages can disappear during replacement. The install refreshes the list again.
    guard installing == nil, let record = session.record, session.ready, !packages.isEmpty else { return }
    let receipts = packages.reconcileReceipts(with: launchers)

    // The list only includes launchers. Ask Android before discarding a receipt.
    func current() -> Bool {
      !Task.isCancelled && session.record?.id == record.id && session.ready && installing == nil
    }
    for (package, id) in receipts {
      guard current(), appManagement.supported else { return }
      guard packages.contains(where: { $0.id == id }) else { continue }
      let installation = settled.installation(of: package)
      let version: Int64?
      do {
        version = try await record.guest.appInfo(package: package).versionCode
      } catch GuestAppError.notInstalled {
        version = nil
      } catch GuestAppError.unsupported {
        return
      } catch {
        // An inconclusive reply leaves the receipt for the next refresh.
        continue
      }
      guard current() else { return }
      guard installation == settled.installation(of: package) else { continue }
      packages.checkReceipt(for: id, installedVersion: version)
    }
  }

  /// Discard alerts and launcher work from the previous installation before
  /// refreshing the app list. A refresh can fail or wait for the launcher lock.
  func packageDidChange(_ package: String) {
    notifications.removeAlerts(for: package)
    launcherRecheck = nil
    pendingLauncherRemoval = nil
    syncTask?.cancel()
    syncTask = nil
    cancelLaunches { $0.package.utf8.elementsEqual(package.utf8) }
  }

  private func cancelLaunches(where obsolete: (GuestApp) -> Bool) {
    for (app, task) in launchTasks where obsolete(app) {
      task.cancel()
      launchTasks[app] = nil
      opening.remove(app.id)
    }
  }

  func launch(_ selection: GuestApp) {
    // An open Info sheet can outlive a change to the app's name or version.
    guard let record = session.record, session.phase == .running,
      let app = selection.id.listed(in: session.library),
      opening.insert(app.id).inserted
    else { return }
    // The grid stays visible until the engine reports its pause. A click in
    // that interval can still open a launcher, which asks the manager to resume.
    let duringPause = session.canResume
    func current() -> Bool {
      !Task.isCancelled && record.id == session.record?.id && session.library.contains(app)
        && (session.ready || (duringPause && session.canResume))
    }
    launchTasks[app] = Task {
      defer {
        if !Task.isCancelled {
          opening.remove(app.id)
          launchTasks[app] = nil
          session.pauseIfIdle()
        }
      }
      do {
        guard !Task.isCancelled, let task = launchTasks[app] else { return }
        let icon = await icon(for: app)
        guard current() else { return }
        let url = try await makeLauncher(app, icon: icon, task: task)
        guard current() else { return }
        let launch = NSWorkspace.OpenConfiguration()
        // A launch already submitted to Launch Services cannot be cancelled
        // when the user stops Android. Bind this launch to the original VM.
        launch.arguments = ["--session", record.id.uuidString]
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: launch)
      } catch {
        if !Task.isCancelled {
          self.error = LibraryFailure("Couldn’t open \(app.label)", error.localizedDescription)
        }
      }
    }
  }
}
