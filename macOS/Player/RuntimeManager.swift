import AppKit
import AppLaunchers
import AVFoundation
import EngineClient
import Foundation
import Lifecycle
import PlayerCore

@MainActor
final class RuntimeManager: NSObject, ObservableObject {
  typealias Phase = AndroidLifecycle.Phase

  private static let pauseKey = "pauseAfterLastApp"
  private static let microphoneOffline = "Start Android to share the microphone."
  private static let microphoneOff = "Android records silence."
  private static let microphoneOn = "Android can record from this Mac's microphone."
  private static let microphonePaused = "Resume Android to share the microphone."
  private static let microphoneWillResume =
    "Android is paused. Sharing continues when you resume."
  private static let microphoneDenied =
    "Allow microphone access for Emulatte in System Settings, then turn this on again."
  private static let microphoneNeedsNewerBuild =
    "Microphone sharing needs a newer build of Emulatte."
  static let requestWake = Notification.Name("org.local.emulatte.wake")
  static let requestSystem = Notification.Name("org.local.emulatte.showSystem")
  static let wakeReady = Notification.Name("org.local.emulatte.wakeReady")
  static let startFailed = Notification.Name("org.local.emulatte.startFailed")
  static let sessionEnded = Notification.Name("org.local.emulatte.sessionEnded")
  static let willPause = Notification.Name("org.local.emulatte.willPause")
  static let pauseCancelled = Notification.Name("org.local.emulatte.pauseCancelled")

  /// Only public identifiers travel over distributed notifications. A request
  /// never supplies an executable, engine path or package to the manager.
  struct WakeRequest: Equatable, Sendable {
    let pid: pid_t
    let token: UUID
    let session: UUID?

    init(session: UUID?) {
      pid = getpid()
      token = UUID()
      self.session = session
    }

    var payload: String {
      "\(pid):\(token.uuidString):\(session?.uuidString ?? "")"
    }

    init?(_ notification: Notification) {
      guard let text = notification.object as? String else { return nil }
      let parts = text.split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 3, let pid = Int32(parts[0]), pid > 1,
        let token = UUID(uuidString: String(parts[1]))
      else { return nil }
      self.pid = pid
      self.token = token
      session = UUID(uuidString: String(parts[2]))
      if !parts[2].isEmpty && session == nil { return nil }
    }
  }

  // Keep unfinished edits out of defaults. Menu and Dock starts must see them too.
  @Published var invalidNumbers: [String: String] = [:]
  let imageSetup = ImageSourceModel.configured()
  @Published var settings: RuntimeConfiguration {
    didSet {
      settings.save(testing: imageSetup?.testHost != nil)
      if settings.images != oldValue.images || settings.mode != oldValue.mode
        || settings.selection != oldValue.selection
      {
        damagedInstance = nil
        damagedInstanceIsRemovable = false
      }
      selectHostState()
      if settings.selection != oldValue.selection || settings.mode != oldValue.mode,
        phase == .stopped
      {
        updates.refresh()
      }
    }
  }
  @Published var pauseAfterLastApp = UserDefaults.standard.bool(forKey: RuntimeManager.pauseKey) {
    didSet {
      UserDefaults.standard.set(pauseAfterLastApp, forKey: Self.pauseKey)
      pauseIfIdle()
    }
  }
  @Published private(set) var phase: Phase = .stopped
  @Published private(set) var selectingInstance = false
  @Published private(set) var library: [GuestApp] = []
  @Published private(set) var sdk = 37
  @Published private(set) var graphics: String?
  @Published private(set) var gpuHasFrame = false
  @Published private(set) var gpuStallMilliseconds: Int?
  @Published private(set) var bootTime: Duration?
  @Published private(set) var record: SessionRecord?
  @Published private(set) var hasControl = false
  @Published private(set) var diskWarning: String?
  /// The instance that stopped the last start. Cleared by the next one.
  @Published private(set) var damagedInstance: URL?
  /// Removing that instance is a sensible way out, as for one in the old layout.
  @Published private(set) var damagedInstanceIsRemovable = false
  /// The engine's state of the instance, and an update that waits.
  private(set) lazy var updates = InstanceUpdates(session: self)
  @Published private(set) var gates = RuntimeGates(engine: [], image: [])
  @Published private(set) var instanceFeatures = InstanceFeatures()
  let camera = CameraSharing(source: CameraFeed())
  /// The user's choice for this session. It outlasts a pause, unlike `microphoneEnabled`.
  @Published private(set) var microphoneChosen = false
  @Published private(set) var microphoneEnabled = false
  @Published private(set) var microphoneBusy = false
  @Published private(set) var microphoneStatus = RuntimeManager.microphoneOffline
  @Published var error: String?
  let location = LocationFeed()
  var onStop: (() -> Void)?
  var onReady: ((SessionRecord) -> Void)?
  var onShowLibrary: (() -> Void)?
  var onShowSystem: (() -> Void)?
  var hasSystemWindow: (() -> Bool)?
  var hasLibraryWindow: (() -> Bool)?
  var canPauseWhenIdle: (() -> Bool)?
  var mirrorsNotifications: (() -> Bool)?
  var installing: (() -> AndroidLifecycle.Install?)?
  var transferring: (() -> Bool)?
  var onTermination: ((Bool) -> Void)?
  var onPause: ((Bool) -> Void)?
  var onRejectedLauncher: ((NSRunningApplication, URL) -> Void)?
  var onAcceptedLauncher: ((URL) -> Void)?

  private var plan: RuntimePlan?
  private var preparing: Task<RuntimePlan, Error>?
  private var systemRequestedBy: pid_t?
  private var sessionLock: SessionLock?
  private var frameNames = Set<String>()
  private var attachedPrimaryGeneration: UInt32?
  private var control: EngineControl?
  private var connection: Task<Void, Never>?
  private var subscription: Task<Void, Never>?
  private var stopping: Task<Void, Never>?
  @Published private var pauseTarget: Bool?
  private var pauseRequested: Bool { pauseTarget != nil }
  private var resumeAfterPause = false
  let background = BackgroundActivity()
  /// Launchers that passed the check.
  private var launchers: [pid_t: NSRunningApplication] = [:]
  private struct HeldRequest: Equatable {
    let name: Notification.Name
    let request: WakeRequest
  }
  private var checks = LauncherChecks<NSRunningApplication, HeldRequest>()
  private var waiting: [pid_t: WakeRequest] = [:]
  private var failed: [pid_t: UUID] = [:]
  // A Dock launcher starts without a session. Once answered it belongs to
  // that VM for its lifetime, including retries already in the event queue.
  private var launcherSessions: [pid_t: UUID] = [:]
  private var identifier = UUID()
  private var latestRefresh = UUID()
  private var started = ContinuousClock.now
  let clipboard = ClipboardSync()
  private var clockSession: GuestClockSession?
  private var clockSyncTask: Task<Void, Never>?
  private var clockRetryTask: Task<Void, Never>?
  private var clockSyncGeneration = 0
  private var needsClockSyncBeforeLaunch = false
  let hostState = HostStateMatcher()
  private var microphoneTask: Task<Void, Never>?
  private var microphoneGeneration = 0

  var runtime: URL? { plan?.runtime }
  var instance: URL? { plan?.instance }
  /// Also known while Android is stopped, so its files can be found and restored.
  var instanceFolder: URL? {
    guard settings.mode == .managed else { return nil }
    return instance ?? damagedInstance ?? settings.selection?.folder
  }
  var ownsEngine: Bool { plan?.process != nil }
  var engineIdentity: EngineIdentity? { plan?.identity }
  func engineStats() async throws -> EngineStats? { try await control?.stats() }
  var enginePID: pid_t? {
    guard let process = plan?.process, process.isRunning else { return nil }
    return process.processIdentifier
  }
  var ready: Bool { phase == .running && pauseTarget != true }

  override init() {
    settings =
      RuntimeConfiguration.saved(testing: imageSetup?.testHost != nil)
      ?? {
        var initial = RuntimeConfiguration()
        if let hz = NSScreen.screens.map(\.maximumFramesPerSecond).max(), hz > 0 {
          initial.refreshRate = min(240, max(24, hz))
        }
        return initial
      }()
    super.init()
    selectHostState()
    // A quit or a crash can have left an update waiting. The engine says so.
    updates.refresh()
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(wake(_:)), name: Self.requestWake, object: nil)
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(wake(_:)), name: Self.requestSystem, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(launcherExited(_:)),
      name: NSWorkspace.didTerminateApplicationNotification,
      object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(hostClockOrWakeChanged(_:)),
      name: NSWorkspace.didWakeNotification,
      object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(hostClockOrWakeChanged(_:)),
      name: .NSSystemClockDidChange,
      object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(hostClockOrWakeChanged(_:)),
      name: .NSSystemTimeZoneDidChange,
      object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(becameActive),
      name: NSApplication.didBecomeActiveNotification,
      object: nil)
  }

  private func selectHostState() {
    if let plan {
      hostState.select(plan.selection?.id)
    } else {
      hostState.select(settings.mode == .managed ? settings.selection?.id : nil)
    }
  }

  /// Where a launcher would be, for a process that says it is one. The name
  /// and place are easy to copy, so this alone earns no trust.
  private func claimedLauncher(_ app: NSRunningApplication) -> URL? {
    guard app.bundleIdentifier?.hasPrefix(PlayerPaths.identifier + ".launcher.") == true,
      let bundle = app.bundleURL,
      bundle.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
        == PlayerPaths.launchers.standardizedFileURL.path
    else { return nil }
    return bundle
  }

  /// Whether to keep Android awake for this process. One that has not been
  /// checked yet may be about to ask for a session.
  private func mayBeLauncher(_ app: NSRunningApplication) -> Bool {
    let pid = app.processIdentifier
    return launchers[pid] == app || (!checks.refused(app, pid: pid) && claimedLauncher(app) != nil)
  }

  /// Compares the running code with this program. That reads both programs and
  /// waits for Security, so it must stay off the main thread and off Swift's own.
  private nonisolated static func isGenuine(_ pid: pid_t, launcher: URL) async -> Bool {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        let program = try? AppLauncher.program
        continuation.resume(
          returning: program.map {
            AppLauncher.isRunning(
              pid, launcher: launcher, in: PlayerPaths.launchers, executable: $0)
          } ?? false)
      }
    }
  }

  @objc private func launcherExited(_ note: Notification) {
    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    else { return }
    let pid = app.processIdentifier
    checks.forget(app, pid: pid)
    // A launcher asks for a session before it opens a display. One that never
    // passed the check has nothing to give back, but may have held up a pause.
    guard launchers[pid] == app else {
      if claimedLauncher(app) != nil { pauseIfIdle() }
      return
    }
    let session = launcherSessions[pid]
    launchers[pid] = nil
    if systemRequestedBy == pid { systemRequestedBy = nil }
    waiting[pid] = nil
    failed[pid] = nil
    launcherSessions[pid] = nil
    // Android may already be booting a new session after a guest reboot.
    guard session == nil || session == record?.id else { return }
    background.handle(.appClosed, session: self, excluding: pid)
    guard let record, let control else { return }
    Task { [weak self] in
      let leases = await DisplayLease.abandoned(session: record.id, pid: pid)
      guard let self, self.record?.id == record.id else { return }
      for lease in leases { unplug(lease, of: record, control: control) }
    }
  }

  private func unplug(_ lease: DisplayLease, of record: SessionRecord, control: EngineControl) {
    control.post(.touch(display: lease.index, contacts: []))
    control.post(.displayOff(lease.index)) { [weak self, lease] result in
      switch result {
      case .success: lease.markDisconnected()
      case .failure(let failure):
        Task { @MainActor in
          guard let self, self.record?.id == record.id else { return }
          self.error =
            "Could not close Android display \(lease.index). \(failure.localizedDescription)"
        }
      }
    }
  }

  var runningApps: [NSRunningApplication] {
    guard let record else { return [] }
    return launchers.values.filter {
      !$0.isTerminated && launcherSessions[$0.processIdentifier] == record.id
    }
  }

  func backgroundState(excluding pid: pid_t? = nil) -> AndroidLifecycle.State {
    // A launcher can appear in the workspace before its first wake request.
    let hasApps = !waiting.isEmpty || NSWorkspace.shared.runningApplications.contains { app in
      if let session = launcherSessions[app.processIdentifier], session != record?.id {
        return false
      }
      return app.processIdentifier != pid && !app.isTerminated && mayBeLauncher(app)
    }
    return AndroidLifecycle.State(
      phase: phase, local: settings.mode == .managed, configured: settings.isConfigured,
      keepReady: background.keepReady, pauseAfterLastApp: pauseAfterLastApp, hasApps: hasApps,
      hasSystemWindow: hasSystemWindow?() == true, hasLibraryWindow: hasLibraryWindow?() == true,
      busy: pauseRequested || canPauseWhenIdle?() != true,
      mirrorsNotifications: mirrorsNotifications?() == true, installing: installing?(),
      transferring: transferring?() == true, engineRunning: plan?.process?.isRunning == true)
  }

  func pauseIfIdle() { background.handle(.activityChanged, session: self) }

  func wakeSystemWindow() {
    if phase == .paused || pauseRequested { wakeForWindow() } else { pauseIfIdle() }
  }

  func wakeForWindow() {
    if pauseRequested { resumeAfterPause = true }
    background.handle(.openApp, session: self)
  }

  @objc private func wake(_ note: Notification) {
    guard let request = WakeRequest(note),
      let source = NSRunningApplication(processIdentifier: request.pid)
    else { return }
    // Every open copy hears this. The one that manages Android answers, and
    // its launchers may hold a program that this copy would refuse.
    // An image installation takes the same lock in this copy.
    if phase == .stopped, imageSetup?.installing != true, SessionLock.isTaken { return }
    let held = HeldRequest(name: note.name, request: request)
    guard let bundle = claimedLauncher(source) else { return }
    switch checks.receive(held, from: source, pid: request.pid) {
    case .ignore: return
    case .handle: handle(held, from: source)
    case .check: check(source, bundle: bundle)
    }
  }

  private func check(_ source: NSRunningApplication, bundle: URL) {
    let pid = source.processIdentifier
    Task { [weak self] in
      let accepted = await Self.isGenuine(pid, launcher: bundle)
      guard let self, let waited = self.checks.finish(source, pid: pid, accepted: accepted)
      else { return }
      guard accepted else {
        onRejectedLauncher?(source, bundle)
        return
      }
      onAcceptedLauncher?(bundle)
      for held in waited { handle(held, from: source) }
    }
  }

  private func handle(_ held: HeldRequest, from source: NSRunningApplication) {
    let request = held.request
    if let previous = launchers[request.pid], previous != source {
      // The old process exited and its termination notice is still queued.
      waiting[request.pid] = nil
      failed[request.pid] = nil
      launcherSessions[request.pid] = nil
    }
    launchers[request.pid] = source
    if let expected = request.session ?? launcherSessions[request.pid], record?.id != expected {
      answer(request, success: false)
      return
    }
    if held.name == Self.requestSystem {
      guard hasControl else {
        if phase == .starting || phase == .stopped { systemRequestedBy = request.pid }
        return
      }
      onShowSystem?()
      if phase == .waitingForAndroid && !ownsEngine { togglePause() }
      return
    }
    guard failed[request.pid] != request.token, phase != .stopping else {
      if phase == .stopping && failed[request.pid] != request.token { onShowLibrary?() }
      answer(request, success: false)
      return
    }
    let first = waiting[request.pid] != request
    waiting[request.pid] = request
    if phase == .stopped && !settings.isConfigured {
      onShowLibrary?()
      failWaitingLaunchers()
      return
    }
    wakeForWindow()
    if phase == .waitingForAndroid && !ownsEngine && first {
      togglePause()
    } else if ready {
      answerWaitingLaunchers()
    }
  }

  private func answer(_ request: WakeRequest, success: Bool) {
    if waiting[request.pid] == request { waiting[request.pid] = nil }
    if success {
      launcherSessions[request.pid] = record?.id
    } else {
      failed[request.pid] = request.token
    }
    DistributedNotificationCenter.default().postNotificationName(
      success ? Self.wakeReady : Self.startFailed, object: request.token.uuidString,
      userInfo: nil, deliverImmediately: true)
  }

  private func answerWaitingLaunchers() {
    guard ready, !pauseRequested, !waiting.isEmpty else { return }
    if needsClockSyncBeforeLaunch, clockSession != nil {
      if clockSyncTask == nil { syncClock(forWaitingLaunchers: true) }
      return
    }
    for request in waiting.values { answer(request, success: true) }
  }

  var canChangeInstance: Bool {
    phase == .stopped && !selectingInstance && imageSetup?.installing != true
      && !updates.busy && !updates.flow.isGoingBack
  }

  func selectInstance(_ entry: InstanceEntry) {
    guard canChangeInstance, settings.mode == .managed, entry.instance != settings.selection?.id
    else { return }
    let requested = settings
    let source = imageSetup?.source
    selectingInstance = true
    Task {
      let result = await Task.detached(priority: .userInitiated) {
        Result { try requested.selecting(entry, source: source) }
      }.value
      selectingInstance = false
      guard canChangeInstance, settings == requested else { return }
      do {
        let chosen = try result.get()
        if chosen.images != nil {
          // There is a downloaded package but the engine found no disks.
          guard confirmNewInstance(), canChangeInstance, settings == requested else { return }
        }
        invalidNumbers["New data disk"] = nil
        settings = chosen
      } catch {
        self.error = error.localizedDescription
      }
    }
  }

  func chooseImages(_ images: URL?) {
    guard canChangeInstance, settings.mode == .managed,
      !settings.usesImages(images) || (images == nil && settings.selection != nil)
    else { return }
    let requested = settings
    if settings.selection != nil {
      guard confirmNewInstance(), canChangeInstance, settings == requested else { return }
    }
    var chosen = requested
    chosen.images = images
    chosen.selection = nil
    settings = chosen
  }

  private func confirmNewInstance() -> Bool {
    let alert = NSAlert()
    alert.messageText = "Set up Android with an empty data disk?"
    alert.informativeText =
      "Your existing Android instances keep their apps and data. To return to one, stop Android and choose it under Android instance."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Set Up Android")
    return alert.runModal() == .alertSecondButtonReturn
  }

  func start() {
    guard phase == .stopped else { return }
    guard !selectingInstance, imageSetup?.installing != true, !updates.busy else {
      onShowLibrary?()
      failWaitingLaunchers()
      return
    }
    let token = UUID()
    identifier = token
    started = .now
    phase = .starting
    error = nil
    damagedInstance = nil
    damagedInstanceIsRemovable = false
    bootTime = nil
    graphics = nil
    gpuHasFrame = false
    gpuStallMilliseconds = nil
    do {
      if settings.mode == .managed, let field = invalidNumbers.keys.sorted().first {
        throw PlayerError("Enter a positive whole number for \(field).")
      }
      sessionLock = try SessionLock()
    } catch {
      self.error = error.localizedDescription
      finish()
      updates.refresh()
      return
    }
    // Initial image import can cross volumes. Keep the UI responsive and
    // retain the session lock until even a cancelled import has cleaned up.
    let cameraAuthorized = camera.authorized
    let source = imageSetup?.source
    let requested = settings
    let worker = Task.detached(priority: .userInitiated) {
      try requested.prepare(cameraAuthorized: cameraAuthorized, source: source)
    }
    preparing = worker
    Task {
      let result = await worker.result
      preparing = nil
      guard identifier == token, phase == .starting, settings == requested else {
        if case .success(let plan) = result { plan.cleanUp() }
        if identifier == token {
          finish()
          updates.refresh()
        }
        return
      }
      launch(result, token: token)
    }
  }

  private func launch(_ result: Result<RuntimePlan, Error>, token: UUID) {
    do {
      let plan = try result.get()
      self.plan = plan
      if let selection = plan.selection { settings.selection = selection }
      if let process = plan.process {
        process.terminationHandler = { [weak self] finished in
          let status = finished.terminationStatus
          Task { @MainActor in self?.engineExited(token: token, status: status) }
        }
        try process.run()
        plan.recordEngineVersion()
        updates.engineStarted(plan, token: token)
      }
      connection = Task { [weak self] in
        do {
          try await self?.connect(plan, token: token)
        } catch is CancellationError {
          return
        } catch {
          guard let self, self.identifier == token, !Task.isCancelled else { return }
          // Let the termination handler report the engine's exit status.
          if let process = plan.process, !process.isRunning { return }
          self.error = error.localizedDescription
          self.stop()
        }
      }
    } catch {
      self.error = error.localizedDescription
      damagedInstance = (error as? PlayerError)?.damagedInstance
      damagedInstanceIsRemovable = (error as? PlayerError)?.offersRemoval == true
      finish()
      updates.refresh()
    }
  }

  /// Opens the folder that holds the instance if the instance itself is gone.
  func showInstanceInFinder() {
    guard let folder = instanceFolder else { return }
    if FileManager.default.fileExists(atPath: folder.path) {
      NSWorkspace.shared.activateFileViewerSelecting([folder])
    } else {
      NSWorkspace.shared.open(folder.deletingLastPathComponent())
    }
  }

  func setAsideAndStartFresh() {
    guard canChangeInstance, let folder = damagedInstance, settings.selection?.folder == folder
    else { return }
    // The new instance comes from this folder, not from the damaged snapshot.
    guard let images = settings.images, FileManager.default.fileExists(atPath: images.path) else {
      error = "Choose the Android image folder first. Emulatte needs it to start fresh."
      return
    }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Set this Android instance aside?"
    alert.informativeText =
      "Emulatte renames its folder and starts a new Android with an empty data disk. Your apps and data stay in the renamed folder. Nothing is deleted, so both take up space."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Set Aside and Start Fresh")
    guard alert.runModal() == .alertSecondButtonReturn, canChangeInstance,
      damagedInstance == folder, settings.selection?.folder == folder, settings.images == images
    else { return }
    do {
      _ = try InstanceSelection.setAside(folder)
      settings.selection = nil
      start()
    } catch {
      self.error = error.localizedDescription
    }
  }

  /// For an instance that this version can never open, such as one from before
  /// the current layout. Nothing is deleted without this question.
  func removeDamagedInstance() {
    guard canChangeInstance, damagedInstanceIsRemovable, let folder = damagedInstance else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Move this Android instance to the Trash?"
    // The engine calls leftovers the old layout too, so say what is there.
    alert.informativeText =
      "\(InstanceStore.summary(of: folder)) This version of Emulatte can't open an Android in it. The folder stays in the Trash until you empty it, and its space is freed then. Start Android afterwards to set up a new one."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
    alert.addButton(withTitle: "Show in Finder")
    let choice = alert.runModal()
    if choice == .alertThirdButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
    guard choice == .alertSecondButtonReturn, canChangeInstance, damagedInstance == folder,
      settings.selection?.folder == folder
    else { return }
    do {
      _ = try InstanceSelection.remove(folder)
      damagedInstance = nil
      damagedInstanceIsRemovable = false
      error = nil
      settings.selection = nil
    } catch {
      self.error = error.localizedDescription
    }
  }

  private func connect(_ plan: RuntimePlan, token: UUID) async throws {
    while true {
      try Task.checkCancellation()
      do {
        control = try EngineControl(socketPath: plan.controlPath)
        break
      } catch EngineError.cannotConnect(_, let code)
        where plan.process != nil && (code == ENOENT || code == ECONNREFUSED)
      {
        try await Task.sleep(for: .milliseconds(150))
      }
    }
    guard let control else { throw EngineError.disconnected }
    let features = try await control.features()
    try Task.checkCancellation()
    // An attached guest can reboot without dropping its socket. Watch its
    // primary generation even when the system window is closed.
    let frames = FrameSubscription.requesting(ownsEngine ? [] : [0], features: features)
    if ownsEngine, frames != .all { try ManagedFrameNames.prepare(in: plan.runtime) }
    // Local network access depends only on the engine, even before Android answers.
    if let selection = plan.selection { instanceFeatures = InstanceFeatures.load(selection.id) }
    gates = RuntimeGates(engine: features, image: [])
    hasControl = true
    // Keep any stream request that arrives before the guest service is ready.
    if plan.camera != nil, features.contains("camera-facing"), let selection = plan.selection {
      camera.connect(instance: selection.id, controlPath: plan.controlPath, camera: plan.camera)
    }
    let initial = try EngineEvents(socketPath: plan.controlPath, frames: frames)
    subscription = Task { [weak self] in
      var events = initial
      do {
        while !Task.isCancelled {
          do {
            for try await event in events {
              guard let self, self.identifier == token, !Task.isCancelled else { return }
              self.receive(event)
            }
            return
          } catch EngineError.disconnected {
            guard self?.identifier == token else { return }
            self?.camera.subscriptionLost()
            // Reconnect only while the original engine still answers.
            while true {
              try await Task.sleep(for: .milliseconds(150))
              guard plan.process?.isRunning != false, self?.identifier == token else { return }
              _ = try await control.features()
              do {
                events = try EngineEvents(socketPath: plan.controlPath, frames: frames)
                // A replay of the same primary layout is not a guest reboot.
                self?.attachedPrimaryGeneration = nil
                break
              } catch EngineError.cannotConnect { continue }
            }
          }
        }
      } catch {
        guard let self, self.identifier == token, !Task.isCancelled else { return }
        if let process = plan.process, !process.isRunning || self.phase == .stopping { return }
        self.error = error.localizedDescription
        self.stop()
      }
    }
    phase = .waitingForAndroid
    if !ownsEngine && (!waiting.isEmpty || systemRequestedBy != nil) { togglePause() }
    if let pid = systemRequestedBy {
      systemRequestedBy = nil
      if let launcher = launchers[pid], !launcher.isTerminated { onShowSystem?() }
    }
    let session = SessionRecord(
      runtime: plan.runtime, refreshRate: ownsEngine ? settings.refreshRate : nil)
    while true {
      try Task.checkCancellation()
      do {
        let result = try await initialLibrary(session.guest)
        try Task.checkCancellation()
        guard identifier == token, plan.process?.isRunning != false else { return }
        try session.publish()
        record = session
        replaceLibrary(result)
        bootTime = started.duration(to: .now)
        phase = .running
        clipboard.connect(session, instance: instance) { [weak self] app in
          guard let self else { return false }
          let pid = app.processIdentifier
          return self.launcherSessions[pid] == session.id && self.launchers[pid] == app
        }
        clockSession = GuestClockSession(guest: session.guest)
        needsClockSyncBeforeLaunch = false
        syncClock()
        hostState.connect(session.guest)
        restoreMicrophoneIfRemembered()
        if ownsEngine {
          location.attach(control: control, guest: session.guest, instance: instance)
        }
        onReady?(session)
        answerWaitingLaunchers()
        pauseIfIdle()
        if ownsEngine { updates.guestReady(session.guest, control: control) }
        if let selection = plan.selection {
          let image = await session.guest.imageFeatures()
          guard !Task.isCancelled, record?.id == session.id else { return }
          if let image {
            instanceFeatures.image = image
            instanceFeatures.save(selection.id)
          }
          gates = RuntimeGates(engine: features, image: instanceFeatures.image)
          if gates.camera {
            if plan.camera == nil {
              camera.connect(instance: selection.id, controlPath: plan.controlPath, camera: nil)
            }
            camera.setRunning(ready)
          } else {
            camera.disconnect()
          }
        }
        return
      } catch GuestError.unavailable {
        // The guest starts listening after Android unlocks the primary user.
      } catch GuestError.transport(let code)
        where [ENOENT, ECONNRESET, ECONNREFUSED, ECONNABORTED, ENOTCONN, EPIPE, ETIMEDOUT, EAGAIN]
        .contains(code)
      {
        // The engine can be reachable before the vsock device is ready.
      }
      try await Task.sleep(for: .milliseconds(500))
    }
  }

  func setReturnFreeMemory(_ enabled: Bool) {
    guard gates.memoryReturn, let selection = plan?.selection else { return }
    instanceFeatures.returnFreeMemory = enabled
    instanceFeatures.save(selection.id)
  }

  func setLocalNetwork(_ allowed: Bool) {
    guard gates.localNetworkGuard, let selection = plan?.selection else { return }
    instanceFeatures.allowLocalNetwork = allowed
    instanceFeatures.save(selection.id)
  }

  /// A guest can restart while vsock is connecting. Only repeat the
  /// read-only startup call, never a user operation such as an install.
  private func initialLibrary(_ guest: GuestClient) async throws -> (sdk: Int, apps: [GuestApp]) {
    try await withThrowingTaskGroup(of: (Int, [GuestApp]).self) { group in
      group.addTask { try await guest.list() }
      group.addTask {
        try await Task.sleep(for: .seconds(10))
        throw GuestError.unavailable
      }
      defer { group.cancelAll() }
      guard let result = try await group.next() else { throw CancellationError() }
      return result
    }
  }

  private func replaceLibrary(_ result: (sdk: Int, apps: [GuestApp])) {
    sdk = result.sdk
    var seen = Set<String>()
    library = result.apps.filter { seen.insert($0.id).inserted }
      .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
  }

  func removedPackage(_ package: String) {
    // A list requested before Android confirmed removal can still be in flight.
    latestRefresh = UUID()
    library.removeAll { $0.package == package }
  }

  func refresh() async throws {
    try Task.checkCancellation()
    guard let record, ready else { throw PlayerError("Start Android to refresh your apps.") }
    // An install and a manual refresh can request the list at the same time.
    let request = UUID()
    latestRefresh = request
    let result: Result<(sdk: Int, apps: [GuestApp]), Error>
    do { result = .success(try await record.guest.list()) } catch { result = .failure(error) }
    try Task.checkCancellation()
    guard record.id == self.record?.id, request == latestRefresh else { throw CancellationError() }
    replaceLibrary(try result.get())
  }

  private func receive(_ event: EngineEvent) {
    switch event {
    case .layout(let layout):
      // With an external engine the same socket survives a guest reboot.
      // The first primary layout then starts the generation counter over.
      if !ownsEngine, layout.display == 0 {
        if let previous = attachedPrimaryGeneration, layout.generation <= previous, record != nil {
          error = "The external Android guest restarted. Connect again to open its new session."
          stop()
          return
        }
        attachedPrimaryGeneration = layout.generation
      }
      if let pid = plan?.process?.processIdentifier,
        layout.sharedMemoryName == "/avo.\(pid).\(layout.display).\(layout.generation)"
      {
        frameNames.insert(layout.sharedMemoryName)
      }
    case .other(let line) where line.hasPrefix("audio playback "):
      if let pid = plan?.process?.processIdentifier, line.hasSuffix(" shm:/avo.\(pid).audio") {
        frameNames.insert("/avo.\(pid).audio")
      }
    case .camera(let facing, let format):
      camera.streaming(facing, format: format)
    case .paused where record != nil: applyPause(true)
    case .resumed where record != nil: applyPause(false)
    case .other(let line) where line.hasPrefix("gpu active "):
      graphics = String(line.dropFirst("gpu active ".count))
    case .other(let line) where line.hasPrefix("gpu first-frame "):
      gpuHasFrame = true
    case .other(let line) where line.hasPrefix("gpu stalled "):
      gpuStallMilliseconds = Int(line.dropFirst("gpu stalled ".count))
    case .other(let line) where BootMilestones(event: line) != nil:
      if let milestone = BootMilestones(event: line) { updates.milestone(milestone) }
    case .other("disk full on") where diskWarning == nil:
      let message =
        "Android is waiting to write to disk. Free space on the Mac volume that holds this instance."
      diskWarning = message
      // While Android stops, the runtime page shows this. An alert could block a quit.
      if error == nil, phase != .stopping { error = message }
      onShowLibrary?()
    case .other("disk full off"):
      clearDiskWarning()
    default: break
    }
  }

  private func clearDiskWarning() {
    guard let diskWarning else { return }
    if error == diskWarning { error = nil }
    self.diskWarning = nil
  }

  private func applyPause(_ paused: Bool) {
    guard record != nil, phase != .stopping else { return }
    let next: Phase = paused ? .paused : .running
    guard phase != next else { return }
    phase = next
    if gates.camera { camera.setRunning(!paused) }
    clipboard.setPaused(paused)
    if paused {
      cancelClockSync()
      hostState.pause()
      turnOffMicrophoneForPause()
      location.suspend()
    } else {
      needsClockSyncBeforeLaunch = true
      syncClock()
      hostState.resume()
      restoreMicrophoneIfRemembered()
      location.resume()
    }
    if !paused || !pauseRequested { onPause?(paused) }
  }

  /// For the Pause and Resume buttons. Android then stays awake after a resume
  /// until an app has been closed.
  func togglePauseByHand() {
    let resuming = phase == .paused
    togglePause()
    if resuming { background.handle(.resumedByUser, session: self) }
  }

  func togglePause() {
    guard let control, !pauseRequested,
      phase == .running || phase == .paused || phase == .waitingForAndroid
    else { return }
    let resuming = phase != .running
    background.reset()
    pauseTarget = !resuming
    if !resuming {
      camera.setRunning(false)
      clipboard.setPaused(true)
      cancelClockSync()
      hostState.pause()
      turnOffMicrophoneForPause()
      location.suspend()
      onPause?(true)
      notify(Self.willPause)
    }
    let token = identifier
    // Enqueue now so stop() cannot send its resume ahead of this pause.
    control.post(resuming ? .resume : .pause) { [weak self] result in
      Task { @MainActor in
        guard let self, self.identifier == token, self.phase != .stopping else { return }
        self.pauseCompleted(result, resuming: resuming)
      }
    }
  }

  private func pauseCompleted(_ result: Result<Void, EngineError>, resuming: Bool) {
    switch result {
    case .success:
      applyPause(!resuming)
      if resuming {
        // A willPause notification can arrive after the socket's resume.
        notify(Self.pauseCancelled)
        control?.wakeDisplay()
      }
    case .failure(let failure):
      pauseTarget = nil
      clipboard.setPaused(phase == .paused)
      onPause?(phase == .paused)
      if phase != .paused {
        hostState.resume()
        notify(Self.pauseCancelled)
        if phase == .running {
          if gates.camera { camera.setRunning(true) }
          restoreMicrophoneIfRemembered()
          location.resume()
        }
      }
      error = failure.localizedDescription
      // The request can come from the menu bar while the library is closed.
      onShowLibrary?()
      if resuming { failWaitingLaunchers() }
      // Asking for the pause cancelled any sync that was under way.
      if phase == .running { syncClock() }
    }
    pauseTarget = nil
    let shouldWake = resumeAfterPause && !resuming && phase == .paused
    resumeAfterPause = false
    if shouldWake {
      togglePause()
    } else {
      answerWaitingLaunchers()
      if case .success = result { pauseIfIdle() }
    }
  }

  private func notify(_ name: Notification.Name) {
    guard let record else { return }
    DistributedNotificationCenter.default().postNotificationName(
      name, object: record.id.uuidString, userInfo: nil, deliverImmediately: true)
  }

  /// Asks only if ending now would cost something. False when the user keeps Android.
  func confirm(_ ending: AndroidLifecycle.Ending) -> Bool {
    guard let warning = backgroundState().warning(before: ending) else { return true }
    let token = identifier
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = warning.title
    alert.informativeText = warning.detail
    alert.addButton(withTitle: warning.cancel)
    alert.addButton(withTitle: warning.proceed).hasDestructiveAction = true
    // The request can come from the menu bar while another app is in front.
    NSApp.activate()
    guard alert.runModal() == .alertSecondButtonReturn else { return false }
    // Android can end or restart under the question. A quit covers the new session too.
    return ending == .quit || identifier == token
  }

  /// For a quit that `confirm` has allowed.
  func stopToQuit() { stop() }

  /// For every Stop, Disconnect and Cancel in the app and its menus.
  func requestStop() {
    guard confirm(.stop) else { return }
    stop()
  }

  /// Ends Android so that the app can go back from an update. The person has
  /// already agreed to lose what the new version wrote.
  func endForUpdate() { stop() }

  /// Shows a message about the last exit once the update flow has let it pass.
  func report(_ message: String) {
    guard phase == .stopped else { return }
    error = message
    onShowLibrary?()
  }

  private func stop() {
    guard phase != .stopped, phase != .stopping else { return }
    phase = .stopping
    failWaitingLaunchers()
    if diskWarning != nil, ownsEngine {
      // Android can't finish until there is room. Say so in place of the alert.
      if error == diskWarning { error = nil }
      onShowLibrary?()
    }
    if let preparing {
      preparing.cancel()
      return
    }
    let client = record?.guest
    let engine = control
    if microphoneEnabled || microphoneTask != nil { engine?.post(.microphone(false)) }
    disconnect()
    guard let process = plan?.process else {
      engine?.close()
      finish()
      return
    }
    guard process.isRunning else {
      // Its termination handler still has to process a pending update.
      engine?.close()
      return
    }
    guard let client else {
      engine?.close()
      // The user stopped a boot before the service was ready.
      process.terminate()
      return
    }
    let token = identifier
    stopping = Task {
      defer { engine?.close() }
      // Also queues behind an in-flight pause. Resume is idempotent.
      try? await engine?.perform(.resume)
      do {
        try Task.checkCancellation()
        try await client.shutdown()
      } catch {
        guard identifier == token, process.isRunning, !Task.isCancelled else { return }
        self.error =
          "Android could not confirm shutdown. \(error.localizedDescription) You can wait or force it to stop."
        replyToQuit(false)
        onShowLibrary?()
      }
    }
  }

  func forceStop() {
    guard phase == .stopping, let process = plan?.process, process.isRunning else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Force Android to stop?"
    alert.informativeText =
      "Android may still be saving data. Forcing it to stop can lose changes or damage the Android disk."
    alert.addButton(withTitle: "Keep Waiting")
    alert.addButton(withTitle: "Force Stop").hasDestructiveAction = true
    let result = alert.runModal()
    guard process.isRunning else { return }
    if result == .alertSecondButtonReturn {
      stopping?.cancel()
      process.terminate()
    } else {
      replyToQuit(false)
    }
  }

  private func replyToQuit(_ allow: Bool) {
    let reply = onTermination
    onTermination = nil
    reply?(allow)
  }

  /// Leaves the event subscription running. Android can still fill the disk while it
  /// shuts down, so `finish` ends that once the engine has gone.
  private func disconnect() {
    gates = RuntimeGates(engine: [], image: [])
    instanceFeatures = InstanceFeatures()
    camera.disconnect()
    connection?.cancel()
    cancelClockSync()
    clipboard.disconnect()
    clockSession = nil
    hostState.disconnect()
    needsClockSyncBeforeLaunch = false
    resetMicrophone(status: Self.microphoneOffline)
    location.detach()
    connection = nil
    record?.withdraw()
    notify(Self.sessionEnded)
    record = nil
    onStop?()
    control = nil
    hasControl = false
    pauseTarget = nil
    resumeAfterPause = false
    background.reset()
  }

  private func engineExited(token: UUID, status: Int32) {
    guard identifier == token else { return }
    let lastError = plan?.log?.lastError
    plan?.recordEngineExit(status: status, lastError: lastError)
    let refusal = EngineRefusal(status: status, lastError: lastError)
    // An update that waits decides what follows a failed start. See UpdateFlow.
    let ownedEngine = ownsEngine
    let updating = updates.isWaiting && ownedEngine
    let asked = phase == .stopping || onTermination != nil
    let androidRan = record != nil || updates.milestones.contains(.start)
    let restart =
      status == 77 && record != nil && phase != .stopping && onTermination == nil && !updating
    if let failure = BootFailure.message(refusal, wasRunning: record != nil) {
      error = failure
      // Its disks need the engine and images they were made with, or a fresh start.
      if status == 79 { damagedInstance = plan?.instance }
    } else if let refused = InstanceText.refusedStart(refusal) {
      error = refused
    } else if !restart, phase != .stopping, status != 0 || record == nil {
      switch status {
      case 0:
        error = "The engine stopped before Android was ready. Check the engine logs."
      case 77:
        error = "Android requested a restart. Start Android again."
      case 75:
        error =
          settings.renderer == nil
          ? "The GPU renderer failed. Choose Use Software next to GPU renderer to try without it."
          : "The GPU renderer failed. Check the renderer folder or clear it to try software rendering."
      case 76:
        error =
          "Android requested a factory reset. Emulatte stopped the VM. Check your backup before restarting."
      case 70:
        error =
          "A virtual CPU stopped unexpectedly. Check the engine log before restarting Android."
      default:
        error =
          "The engine exited with status \(status). Check the image, entitlements and engine logs."
      }
    }
    guard updating else {
      let previous = plan?.selection
      if ownedEngine { updates.engineStopped() }
      finish()
      if restart, settings.mode == .managed, settings.selection == previous {
        start()
      } else if ownedEngine {
        updates.refresh()
      }
      return
    }
    // Hold the message back. The flow may go back or start again without it.
    let usual = asked ? nil : error
    error = nil
    finish()
    updates.engineExited(refusal, asked: asked, androidRan: androidRan, usual: usual)
  }

  private func failWaitingLaunchers() {
    for request in waiting.values { answer(request, success: false) }
  }

  private func finish() {
    failWaitingLaunchers()
    identifier = UUID()
    stopping?.cancel()
    stopping = nil
    if phase != .stopping {
      control?.close()
      disconnect()
    }
    subscription?.cancel()
    subscription = nil
    clearDiskWarning()
    if let process = plan?.process, !process.isRunning {
      for name in frameNames { _ = shm_unlink(name) }
      if let runtime { ManagedFrameNames.remove(in: runtime, pid: process.processIdentifier) }
    }
    frameNames.removeAll()
    systemRequestedBy = nil
    attachedPrimaryGeneration = nil
    plan?.cleanUp()
    plan = nil
    selectHostState()
    sessionLock = nil
    library.removeAll()
    graphics = nil
    phase = .stopped
    if error != nil, onTermination == nil { onShowLibrary?() }
    replyToQuit(true)
  }

  @objc private func hostClockOrWakeChanged(_ note: Notification) {
    if note.name == .NSSystemTimeZoneDidChange { NSTimeZone.resetSystemTimeZone() }
    guard ready, record != nil else { return }
    if note.name == NSWorkspace.didWakeNotification {
      needsClockSyncBeforeLaunch = true
      hostState.send()
    }
    syncClock()
  }

  private func cancelClockSync() {
    clockSyncGeneration &+= 1
    clockSyncTask?.cancel()
    clockSyncTask = nil
    clockRetryTask?.cancel()
    clockRetryTask = nil
  }

  /// `failures` counts the attempts that failed in a row before this one.
  private func syncClock(forWaitingLaunchers: Bool = false, failures: Int = 0) {
    guard ready, let record, let clockSession else {
      needsClockSyncBeforeLaunch = false
      return
    }
    cancelClockSync()
    let generation = clockSyncGeneration
    let sessionID = record.id
    clockSyncTask = Task { [weak self] in
      let outcome = await clockSession.sync(date: .now, timeZone: .autoupdatingCurrent)
      guard let self, self.record?.id == sessionID, self.clockSyncGeneration == generation else {
        return
      }
      self.clockSyncTask = nil
      if outcome == .synced || outcome == .unsupported || forWaitingLaunchers
        || !self.waiting.isEmpty
      {
        self.needsClockSyncBeforeLaunch = false
      }
      if outcome == nil { self.retryClockSync(failures: failures + 1) }
      self.answerWaitingLaunchers()
    }
  }

  /// Apps that are already open need the right time too, so keep trying. A pause,
  /// a disconnect or a newer sync cancels the wait. A launch skips it.
  private func retryClockSync(failures: Int) {
    clockRetryTask = Task { [weak self] in
      let delay = GuestClockSession.retryDelay(afterFailures: failures)
      do { try await Task.sleep(for: delay) } catch { return }
      guard !Task.isCancelled else { return }
      self?.syncClock(failures: failures)
    }
  }

  private static var hasMicrophoneUsageDescription: Bool {
    guard
      let description = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription")
        as? String
    else { return false }
    return !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  func setMicrophone(_ enabled: Bool) {
    if !enabled {
      let status =
        ready ? Self.microphoneOff : (phase == .paused ? Self.microphonePaused : Self.microphoneOffline)
      resetMicrophone(status: status)
      control?.post(.microphone(false))
      return
    }
    guard ready, ownsEngine, let control else {
      microphoneEnabled = false
      return
    }
    guard Self.hasMicrophoneUsageDescription else {
      resetMicrophone(status: Self.microphoneNeedsNewerBuild)
      return
    }
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .denied, .restricted:
      resetMicrophone(status: Self.microphoneDenied)
    case .authorized:
      enableMicrophoneOnEngine(control, requestPermission: false)
    case .notDetermined:
      enableMicrophoneOnEngine(control, requestPermission: true)
    @unknown default:
      resetMicrophone(status: Self.microphoneDenied)
    }
  }

  /// Only a resume finds a choice to restore. Every session starts with sharing off.
  private func restoreMicrophoneIfRemembered() {
    guard ready, ownsEngine, let control else { return }
    guard microphoneChosen else {
      if !microphoneEnabled && !microphoneBusy { microphoneStatus = Self.microphoneOff }
      return
    }
    guard Self.hasMicrophoneUsageDescription else {
      resetMicrophone(status: Self.microphoneNeedsNewerBuild)
      return
    }
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      enableMicrophoneOnEngine(control, requestPermission: false)
    case .denied, .restricted:
      resetMicrophone(status: Self.microphoneDenied)
    case .notDetermined:
      // Never open the macOS permission prompt without an explicit user toggle.
      resetMicrophone(status: Self.microphoneOff)
    @unknown default:
      resetMicrophone(status: Self.microphoneOff)
    }
  }

  private func enableMicrophoneOnEngine(_ control: EngineControl, requestPermission: Bool) {
    microphoneGeneration &+= 1
    microphoneTask?.cancel()
    let generation = microphoneGeneration
    let token = identifier
    microphoneBusy = true
    microphoneStatus =
      requestPermission ? "Checking microphone access…" : "Turning on microphone…"
    microphoneTask = Task { [weak self] in
      if requestPermission {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard let self, self.identifier == token, self.microphoneGeneration == generation else {
          return
        }
        guard granted else {
          self.resetMicrophone(status: Self.microphoneDenied)
          return
        }
      }
      guard let self, self.identifier == token, self.microphoneGeneration == generation else {
        return
      }
      guard self.ready, self.control === control else {
        self.microphoneBusy = false
        return
      }
      do {
        try await control.perform(.microphone(true))
        guard self.identifier == token, self.microphoneGeneration == generation else { return }
        guard self.ready else {
          control.post(.microphone(false))
          self.microphoneBusy = false
          self.microphoneEnabled = false
          return
        }
        self.microphoneBusy = false
        self.microphoneEnabled = true
        self.microphoneChosen = true
        self.microphoneStatus = Self.microphoneOn
      } catch {
        guard self.identifier == token, self.microphoneGeneration == generation else { return }
        self.resetMicrophone(
          status: "Could not turn on the microphone. \(error.localizedDescription)")
      }
    }
  }

  private func turnOffMicrophoneForPause() {
    let active = microphoneEnabled || microphoneTask != nil
    let chosen = microphoneChosen
    resetMicrophone(status: chosen ? Self.microphoneWillResume : Self.microphonePaused)
    microphoneChosen = chosen
    if active { control?.post(.microphone(false)) }
  }

  private func resetMicrophone(status: String) {
    microphoneGeneration &+= 1
    microphoneTask?.cancel()
    microphoneTask = nil
    microphoneBusy = false
    microphoneEnabled = false
    microphoneChosen = false
    microphoneStatus = status
  }

  @objc private func becameActive() {
    camera.refresh()
    guard microphoneEnabled, Self.hasMicrophoneUsageDescription else { return }
    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
      resetMicrophone(status: Self.microphoneDenied)
      control?.post(.microphone(false))
    }
  }
}
