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
  static let requestWake = Notification.Name("org.local.emulatte.wake")
  static let requestGetApps = Notification.Name("org.local.emulatte.getApps")
  static let requestSettings = Notification.Name("org.local.emulatte.showSettings")
  static let requestMute = Notification.Name("org.local.emulatte.mute")
  static let requestUnmute = Notification.Name("org.local.emulatte.unmute")
  static let speakerKey = "androidSpeakerSession"
  static let requestSystem = Notification.Name("org.local.emulatte.showSystem")
  static let wakeReady = Notification.Name("org.local.emulatte.wakeReady")
  static let startFailed = Notification.Name("org.local.emulatte.startFailed")
  /// Another Android is in the way. The user info names its `instance` and `boot`, if stopping it
  /// would help.
  static let otherAndroid = Notification.Name("org.local.emulatte.otherAndroid")
  /// A switch to the `instance` in the user info is under way.
  static let switchingAndroid = Notification.Name("org.local.emulatte.switchingAndroid")
  /// The manager got the request. The answer can take as long as Android does.
  static let wakeHeard = Notification.Name("org.local.emulatte.wakeHeard")
  static let sessionEnded = Notification.Name("org.local.emulatte.sessionEnded")
  static let willPause = Notification.Name("org.local.emulatte.willPause")
  static let pauseCancelled = Notification.Name("org.local.emulatte.pauseCancelled")

  /// Only public identifiers travel over distributed notifications. A request
  /// never supplies an executable, engine path or package to the manager.
  struct WakeRequest: Equatable, Sendable {
    let pid: pid_t
    let token: UUID
    let session: UUID?
    /// The boot that the person agreed to stop for this launcher, not just its instance.
    let replacing: UUID?

    init(session: UUID?, replacing: UUID? = nil) {
      pid = getpid()
      token = UUID()
      self.session = session
      self.replacing = replacing
    }

    var payload: String {
      [String(pid), token.uuidString, session?.uuidString ?? "", replacing?.uuidString ?? ""]
        .joined(separator: ":")
    }

    init?(_ notification: Notification) {
      guard let text = notification.object as? String else { return nil }
      let parts = text.split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 4, let pid = Int32(parts[0]), pid > 1,
        let token = UUID(uuidString: String(parts[1]))
      else { return nil }
      self.pid = pid
      self.token = token
      session = UUID(uuidString: String(parts[2]))
      if !parts[2].isEmpty && session == nil { return nil }
      replacing = UUID(uuidString: String(parts[3]))
      if !parts[3].isEmpty && replacing == nil { return nil }
    }
  }

  // Keep unfinished edits out of defaults. Menu and Dock starts must see them too.
  @Published var invalidNumbers: [RuntimeLabels.Field: String] = [:]
  /// Fields left empty, which follow this Mac and show its number as a placeholder.
  @Published var emptiedNumbers: Set<RuntimeLabels.Field> = []
  let imageSetup = ImageSourceModel.configured()
  private let diskSetup = DiskSetup<InstanceFolder>()
  @Published var settings: RuntimeConfiguration {
    didSet {
      RecoveredSettings.withUserAction { settings.save(testing: imageSetup?.testHost != nil) }
      if settings.images != oldValue.images || settings.mode != oldValue.mode
        || settings.selection != oldValue.selection
      {
        exitRecovery = nil
        damagedInstance = nil
        damagedInstanceIsRemovable = false
        diskSetup.approvedFolder = nil
      }
      selectHostState()
      if settings.selection != oldValue.selection || settings.mode != oldValue.mode,
        phase == .stopped
      {
        updates.refresh()
      } else if settings.executable != oldValue.executable, phase == .stopped {
        updates.checkSoundSupport()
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
  private(set) var supportsInstallPrompt = false
  @Published private(set) var graphics: String?
  @Published private(set) var gpuHasFrame = false
  @Published private(set) var gpuStallMilliseconds: Int?
  @Published private(set) var bootTime: Duration?
  @Published private(set) var record: SessionRecord?
  @Published private(set) var hasControl = false
  @Published private(set) var diskWarning: String?
  @Published private(set) var spaceReturnNotice: String?
  /// The engine can find a changed folder after the last state query.
  @Published private(set) var exitRecovery: InstanceRecovery?
  /// The instance that stopped the last start. Cleared by the next one.
  @Published private(set) var damagedInstance: URL?
  /// Removing that instance is a sensible way out, as for one in the old layout.
  @Published private(set) var damagedInstanceIsRemovable = false
  /// The engine's state of the instance, and an update that waits.
  private(set) lazy var updates = InstanceUpdates(session: self)
  @Published private(set) var gates = RuntimeGates(engine: [], image: [])
  @Published private(set) var instanceFeatures = InstanceFeatures()
  let camera = CameraSharing(
    source: CameraFeed(), trustsSavedChoice: SystemSignatures().isDevelopmentBuild)
  let microphone = MicrophoneSharing(
    access: RuntimeManager.microphoneAccess,
    requestAccess: { await AVCaptureDevice.requestAccess(for: .audio) },
    development: RuntimeLabels.current.development)
  @Published var error: String? {
    didSet {
      if let notice = panelNotice.lineChanged(from: oldValue, to: error) { error = notice }
    }
  }
  let location = LocationFeed()
  var onStop: (() -> Void)?
  var onReady: ((SessionRecord) -> Void)?
  var onGetApps: (() -> Void)?
  var onShowLibrary: (() -> Void)?
  var onShowSystem: (() -> Void)?
  var hasSystemWindow: (() -> Bool)?
  var hasLibraryWindow: (() -> Bool)?
  var canPauseWhenIdle: (() -> Bool)?
  var mirrorsNotifications: (() -> Bool)?
  var installing: (() -> AndroidLifecycle.Install?)?
  var transferring: (() -> Bool)?
  var onTermination: ((Bool) -> Void)?
  let instanceTasks = QuitTasks()
  /// The person has confirmed a quit and Android has stopped. Only a clean-up is
  /// left, and nothing may start or change an instance during that.
  var quitPending = false {
    didSet {
      if quitPending, imageSetup?.installing == true { imageSetup?.cancel() }
      updates.quitChanged()
    }
  }
  var onPause: ((Bool) -> Void)?
  var onRejectedLauncher: ((NSRunningApplication, URL, LauncherRetry) -> Void)?
  var onAcceptedLauncher: ((URL) -> Void)?

  private var plan: RuntimePlan?
  /// Gives launchers their connections. Nil for an engine with named sockets.
  private var host: LauncherHost?
  private var sessionRoute: SessionRoutes.Registration?
  private var preparing: Task<RuntimePlan, Error>?
  private var systemRequest = SystemRequest<LauncherOwner>()
  private var sessionLock: SessionLock?
  private var frameNames = Set<String>()
  private var attachedPrimaryGeneration: UInt32?
  private var control: EngineControl?
  @Published private(set) var output: AndroidOutput?
  private var outputWorker: Task<Void, Never>?
  private var readOutput = false
  private var outputControl: EngineControl?
  /// Only for an engine of our own. Another one's displays can belong to anybody.
  private var unheldPanels: UnheldPanels?
  private var panelNotice = WaitingNotice()
  private var stallWarning = StallWarning()
  private var reportedOutputFailure = false
  private var connection: Task<Void, Never>?
  private var subscription: Task<Void, Never>?
  private var stopReason: UpdateFlow.Stop?
  private var stopping: Task<Void, Never>?
  @Published private var pauseTarget: AndroidLifecycle.PauseTransition?
  private var pauseRequested: Bool { pauseTarget != nil }
  let background = BackgroundActivity()
  /// Launchers that passed the check.
  private var launchers: [pid_t: NSRunningApplication] = [:]
  private struct HeldRequest: Equatable {
    let name: Notification.Name
    let request: WakeRequest
    let started: UInt64

    // AppKit can report a stale isTerminated until the next run loop turn.
    var isRunning: Bool { EnginePeer.startTime(of: request.pid) == started }
  }
  private var checks = LauncherChecks<NSRunningApplication, HeldRequest>()
  private var waiting: [pid_t: HeldRequest] = [:]
  private var failed = FailedRequests()
  // A Dock launcher starts without a session. Once answered it belongs to
  // that VM for its lifetime, including retries already in the event queue.
  private var launcherSessions: [pid_t: UUID] = [:]
  /// Which Android each of them belongs to, from the check of its code.
  private var owners: [pid_t: LauncherOwner] = [:]
  private typealias Boot = InstanceSwitch<LauncherOwner>.Boot
  private var switcher = InstanceSwitch<LauncherOwner>()
  private var switchCheck: Task<Void, Never>?
  /// What the accepted switch starts. The plan holds the instance's lock.
  private var prepared: (plan: RuntimePlan, settings: RuntimeConfiguration)?
  /// The launchers to tell if the switch fails, by their request.
  private var switchRequests: [UUID: WakeRequest] = [:]
  private var identifier = UUID()
  private var latestRefresh = UUID()
  private var started = ContinuousClock.now
  let clipboard = ClipboardSync()
  private var clockSession: GuestClockSession?
  private var clockSyncTask: Task<Void, Never>?
  private var clockRetryTask: Task<Void, Never>?
  private var clockSyncGeneration = 0
  private var needsClockSyncBeforeLaunch = false
  private var hostChanges: HostChanges?
  let hostState = HostStateMatcher()

  var runtime: URL? { plan?.runtime }
  var route: EngineRoute? { plan?.route }
  /// Whether Android keeps each window's requests to its own display.
  var isolatesWindows: Bool? { host?.isolatesWindows }
  var runningInstanceID: UUID? { plan?.selection?.id }
  /// Whose launchers to make for the apps that Android lists.
  var launcherOwner: LauncherOwner { runningInstanceID.map(LauncherOwner.instance) ?? .attached }
  var instance: URL? { plan?.instance }
  /// Also known while Android is stopped, so its files can be found and restored.
  var instanceFolder: URL? {
    guard settings.mode == .managed else { return nil }
    return instance ?? damagedInstance ?? settings.selection?.folder
  }
  var ownsEngine: Bool { plan?.process != nil }
  var engineIdentity: EngineIdentity? { plan?.identity }
  func engineStats() async throws -> EngineStats? {
    guard let control else { return nil }
    let stats = try await control.stats()
    // The engine stops trying on this volume for the rest of this run.
    if control === self.control, spaceReturnNotice == nil,
      let message = gates.spaceReturnMessage(
        enabled: instanceFeatures.returnFreeSpace, unsupported: stats.punchUnsupported)
    {
      spaceReturnNotice = message
    }
    return stats
  }
  var enginePID: pid_t? {
    guard let process = plan?.process, process.isRunning else { return nil }
    return process.processIdentifier
  }
  var ready: Bool { phase == .running && (pauseTarget == nil || pauseTarget == .resuming) }
  /// A pause can be on its way before the engine reports it.
  var canResume: Bool { phase == .paused || (phase == .running && !ready) }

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
    for name in [Self.requestWake, Self.requestSystem, Self.requestSettings, Self.requestGetApps,
                 Self.requestMute, Self.requestUnmute] {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(wake(_:)), name: name, object: nil)
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(launcherExited(_:)),
      name: NSWorkspace.didTerminateApplicationNotification,
      object: nil)
    hostChanges = HostChanges([
      (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
      (.default, .NSSystemClockDidChange), (.default, .NSSystemTimeZoneDidChange),
    ]) { [weak self] in self?.hostClockOrWakeChanged($0) }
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
  private nonisolated static func checkedApp(of pid: pid_t, launcher: URL) async -> LauncherApp? {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        let program = try? AppLauncher.program
        continuation.resume(
          returning: program.flatMap {
            AppLauncher.app(
              ofProcess: pid, launcher: launcher, in: PlayerPaths.launchers, executable: $0)
          })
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
    owners[pid] = nil
    systemRequest.forget(pid)
    waiting[pid] = nil
    failed.forget(pid)
    launcherSessions[pid] = nil
    // Android may already be booting a new session after a guest reboot.
    guard session == nil || session == record?.id else { return }
    background.handle(.appClosed, session: self, excluding: pid)
    checkPanels()
    if let host { return host.exited(pid) }
    guard let record, let control else { return }
    Task { [weak self] in
      let leases = await DisplayLease.abandoned(session: record.id, pid: pid)
      guard let self, self.record?.id == record.id else { return }
      for lease in leases { unplug(lease, of: record, control: control) }
    }
  }

  /// Looks for displays that stayed on without a window.
  private func checkPanels() {
    guard let unheldPanels else { return }
    Task { await unheldPanels.look() }
  }

  private func watchPanels(of session: SessionRecord, control: EngineControl) {
    let id = session.id
    let changes = PanelChanges(guest: session.guest) { try await control.finish($0) }
    unheldPanels = UnheldPanels(
      listed: { Set(try await session.guest.displays().map(\.port)) },
      claim: { DisplayLease.claim($0, session: id) },
      reclaim: { await changes.reclaim($0) }
    ) { [weak self] lost in
      Task { @MainActor in
        guard let self, self.record?.id == id else { return }
        self.reportPanels(UnheldPanels.warning(for: lost))
      }
    }
    // Launchers can have gone while nobody was here to look.
    checkPanels()
  }

  private func reportPanels(_ text: String?) {
    let line = panelNotice.report(text, over: error)
    if line != error { error = line }
  }

  private func forgetPanels() {
    reportPanels(nil)
    if let unheldPanels { Task { await unheldPanels.stop() } }
    unheldPanels = nil
  }

  private func unplug(_ lease: DisplayLease, of record: SessionRecord, control: EngineControl) {
    let changes = PanelChanges(guest: record.guest) { try await control.finish($0) }
    Task { [weak self] in
      do {
        try await changes.unplug(lease.index) { lease.markDisconnected() }
      } catch {
        guard let self, self.record?.id == record.id else { return }
        self.error =
          "Could not close Android display \(lease.index). \(self.connectionFailure(error))"
      }
    }
  }

  var runningApps: [NSRunningApplication] {
    guard let record else { return [] }
    return launchers.values.filter {
      !$0.isTerminated && launcherSessions[$0.processIdentifier] == record.id
    }
  }

  func launcherID(_ process: NSRunningApplication) -> GuestApp.ID? {
    checks.component(of: process, pid: process.processIdentifier)
  }

  func backgroundState(excluding pid: pid_t? = nil) -> AndroidLifecycle.State {
    // A launcher can appear in the workspace before its first wake request.
    let hasApps = !waiting.isEmpty || NSWorkspace.shared.runningApplications.contains { app in
      if let session = launcherSessions[app.processIdentifier], session != record?.id {
        return false
      }
      // It may be asking whether to stop this Android. It has no window here.
      if let owner = owners[app.processIdentifier], let current = currentOwner, owner != current {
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
      transferring: transferring?() == true, engineRunning: plan?.process?.isRunning == true,
      installingImage: imageSetup?.installing == true, downloadingFDroid: GetApps.shared.downloadID != nil)
  }

  func pauseIfIdle() { background.handle(.activityChanged, session: self) }

  func wakeSystemWindow() {
    // Only launchers report .appClosed. Showing Android System must keep the last exit.
    pauseTarget?.focusWindow()
    if phase == .paused && !pauseRequested { togglePause() } else { pauseIfIdle() }
  }

  func wakeForWindow() {
    pauseTarget?.focusWindow()
    background.handle(.openApp, session: self)
  }

  @objc private func wake(_ note: Notification) {
    guard let request = WakeRequest(note),
      let source = NSRunningApplication(processIdentifier: request.pid)
    else { return }
    // Every open copy hears this. The one that manages Android answers, and
    // its launchers may hold a program that this copy would refuse.
    // An image installation takes the same lock in this copy.
    // So does a switch between two starts.
    if phase == .stopped, imageSetup?.installing != true, switcher.active == nil,
      SessionLock.isTaken
    { return }
    guard let bundle = claimedLauncher(source), let started = EnginePeer.startTime(of: request.pid)
    else { return }
    let held = HeldRequest(name: note.name, request: request, started: started)
    if held.name == Self.requestWake { tell(Self.wakeHeard, request) }
    switch checks.receive(held, from: source, pid: request.pid) {
    case .ignore: return
    case .handle: handle(held, from: source)
    case .check: check(source, bundle: bundle)
    }
  }

  private func check(_ source: NSRunningApplication, bundle: URL) {
    let pid = source.processIdentifier
    Task { [weak self] in
      let app = await Self.checkedApp(of: pid, launcher: bundle)
      guard let self, let waited = self.checks.finish(source, pid: pid, accepted: app?.component)
      else { return }
      guard let app else {
        guard let first = waited.first,
          let retry = LauncherRetry(
            session: first.request.session, isRunning: !source.isTerminated && first.isRunning)
        else { return }
        onRejectedLauncher?(source, bundle, retry)
        return
      }
      owners[pid] = app.owner
      onAcceptedLauncher?(bundle)
      for held in waited { handle(held, from: source) }
    }
  }

  private func handle(_ held: HeldRequest, from source: NSRunningApplication) {
    guard !source.isTerminated, held.isRunning else { return }
    let request = held.request
    if let previous = launchers[request.pid], previous != source {
      // The old process exited and its termination notice is still queued.
      waiting[request.pid] = nil
      systemRequest.forget(request.pid)
      failed.forget(request.pid)
      launcherSessions[request.pid] = nil
    }
    launchers[request.pid] = source
    if held.name == Self.requestWake, failed.contains(request.token, of: request.pid) {
      // It asks again until it hears this.
      answer(request, success: false)
      return
    }
    if let expected = request.session ?? launcherSessions[request.pid], record?.id != expected {
      answer(request, success: false)
      return
    }
    if held.name == Self.requestMute || held.name == Self.requestUnmute {
      guard request.session != nil, launcherSessions[request.pid] == request.session else { return }
      changeOutput(.mute(held.name == Self.requestMute))
      return
    }
    if held.name == Self.requestGetApps {
      onGetApps?()
      return
    }
    if held.name == Self.requestSettings {
      onShowLibrary?()
      return
    }
    guard let owner = owners[request.pid] else { return }
    guard !quitPending else {
      answer(request, success: false)
      return
    }
    if held.name == Self.requestSystem {
      showSystem(for: owner, from: held)
      return
    }
    guard opensNow(request, for: owner) else { return }
    guard phase != .stopping else {
      onShowLibrary?()
      answer(request, success: false)
      return
    }
    let first = waiting[request.pid] != held
    waiting[request.pid] = held
    if phase == .stopped && !settings.isConfigured {
      onShowLibrary?()
      failWaitingLaunchers()
      return
    }
    // Only a launcher still waiting when the pause finishes needs a resume.
    background.handle(.openApp, session: self)
    if phase == .waitingForAndroid && !ownsEngine && first {
      togglePause()
    } else if ready {
      answerWaitingLaunchers()
    }
  }

  /// The Android that runs or starts. Nil while stopped, and until a new
  /// instance has its ID.
  private var currentOwner: LauncherOwner? {
    guard phase != .stopped else { return nil }
    return plan.map(Self.owner) ?? selectedOwner
  }

  private var selectedOwner: LauncherOwner? {
    settings.mode == .attach
      ? .attached : settings.selection.map { LauncherOwner.instance($0.id) }
  }

  private static func owner(of plan: RuntimePlan) -> LauncherOwner {
    plan.selection.map { LauncherOwner.instance($0.id) } ?? .attached
  }

  private var currentBoot: Boot? { currentOwner.map { Boot(owner: $0, id: identifier) } }

  /// Only ever shows the launcher's own Android. If that one isn't connected
  /// yet, the request waits with its owner, and `connect` compares them again.
  private func showSystem(for owner: LauncherOwner, from held: HeldRequest) {
    if hasControl, currentOwner == owner {
      onShowSystem?()
      if phase == .waitingForAndroid && !ownsEngine { togglePause() }
    } else if switcher.active?.target == owner
      || (phase == .starting && currentOwner == owner)
      || (phase == .stopped && switcher.active == nil && selectedOwner == owner)
    {
      systemRequest.ask(held.request.pid, owner: owner) { held.isRunning }
    }
  }

  /// A launcher opens its own Android and never the selected one. True if that
  /// one runs, or is the one to start now. Otherwise this answers the launcher,
  /// begins a switch, or leaves the launcher to ask again.
  private func opensNow(_ request: WakeRequest, for owner: LauncherOwner) -> Bool {
    if switcher.active == nil {
      if phase == .stopped {
        guard (owner == .attached) == (settings.mode == .attach) else {
          tell(Self.otherAndroid, request)
          return false
        }
        if selectedOwner == owner {
          // The app reads an instance's state right after it was chosen, and can't start then.
          return !updates.busy && !selectingInstance
        }
        guard canChangeInstance else {
          // The app reads the selected instance for a moment after it opens.
          if imageSetup?.installing == true {
            onShowLibrary?()
            answer(request, success: false)
          }
          return false
        }
      } else {
        // A new instance gets its ID while it starts.
        guard let current = currentOwner else { return false }
        if owner == current { return true }
        guard phase != .stopping, !selectingInstance else { return false }
        if owner == .attached || current == .attached {
          tell(Self.otherAndroid, request)
          return false
        }
      }
    }
    switch switcher.receive(owner, agreed: request.replacing, running: currentBoot) {
    case .open: return true
    case .wait: switchRequests[request.token] = request
    case .ask(let boot):
      guard case .instance(let running) = boot.owner else { break }
      tell(
        Self.otherAndroid, request,
        ["instance": running.uuidString, "boot": boot.id.uuidString])
    case .refuse(let target):
      guard case .instance(let id) = target else { break }
      tell(Self.switchingAndroid, request, ["instance": id.uuidString])
    case .begin(let id):
      guard case .instance(let wanted) = owner else { break }
      switchRequests = [request.token: request]
      check(wanted, for: id)
    }
    return false
  }

  /// Only identifiers travel. The launcher reads the names itself.
  private func tell(
    _ name: Notification.Name, _ request: WakeRequest, _ details: [String: String]? = nil
  ) {
    DistributedNotificationCenter.default().postNotificationName(
      name, object: request.token.uuidString, userInfo: details, deliverImmediately: true)
  }

  /// A cancelled check can still be finishing a disk read. Keep both the
  /// session lock and the selection until the worker has handed back its plan.
  func checkSwitch(
    acquire: @escaping () throws -> SessionLock = { try SessionLock() },
    _ checks: @escaping @MainActor () async throws -> Void
  ) {
    selectingInstance = true
    switchCheck = instanceTasks.start { [self] in
      defer {
        switchCheck = nil
        selectingInstance = false
      }
      guard !Task.isCancelled, !quitPending else { return }
      do {
        if sessionLock == nil { sessionLock = try acquire() }
        let held = sessionLock
        defer { withExtendedLifetime(held) {} }
        try await checks()
      } catch {
        if !Task.isCancelled { failSwitch(error) }
      }
    }
  }

  /// The first half of a switch. Every check and every question comes before the
  /// other Android stops. What is left afterwards is to run the engine.
  private func check(_ wanted: UUID, for id: UUID) {
    let requested = settings
    let source = imageSetup?.source
    let cameraAuthorized = camera.authorized
    checkSwitch { [self] in
      if let field = RuntimeLabels.Field.allCases.first(where: { invalidNumbers[$0] != nil }) {
        throw PlayerError(RuntimeLabels.current.invalidNumber(field))
      }
      let outcome = try await SwitchPreflight.run(
        isCurrent: { switcher.active?.id == id },
        choose: {
          try await InstanceOrigin.settle { answered in
            try await onOwnThread {
              try Task.checkCancellation()
              if let answered { try requested.adopt(answered) }
              return try requested.checkedSelection(Self.entry(wanted), source: source)
            }
          } ask: { refused in
            await self.askOrigin(refused) { self.switcher.active?.id == id }
          }
        },
        // There is a downloaded package but the engine found no disks.
        needsEmptyDisk: { $0.settings.images != nil },
        agreesToEmptyDisk: {
          await ask {
            self.switcher.active?.id == id && self.confirmNewInstance(storageGB: requested.storageGB)
          }
        },
        prepare: { chosen in
          try await onOwnThread {
            try Task.checkCancellation()
            return try chosen.settings.prepare(
              cameraAuthorized: cameraAuthorized, source: source, checking: chosen.folder)
          }
        },
        discard: { $0.cleanUp() },
        keep: { prepared = ($0, $1.settings) },
        agreesToStop: {
          // The launcher has already said that apps close. Ask only about more than that.
          guard phase != .stopped, phase != .stopping else { return true }
          var state = backgroundState()
          state.hasApps = false
          guard let warning = state.warning(before: .stop) else { return true }
          return await ask { self.switcher.active?.id == id && self.agrees(to: warning) }
        })
      switch outcome {
      case .ready: break
      case .cancelled: return callOffSwitch(id)
      case .superseded: return
      }
      // Android can have stopped or restarted during a question.
      switch switcher.checked(id, running: currentBoot) {
      case .stop:
        let boot = phase == .starting || phase == .waitingForAndroid ? self.plan?.process : nil
        stop(.requested, confirmedBoot: boot)
      case .start: startSwitched()
      // The launchers ask again, and hear about the Android that runs now.
      case .abandon: if switcher.active == nil { dropSwitch(tellsLaunchers: false) }
      }
    }
  }

  /// A modal loop inside a task would hold up the main queue, and with it the
  /// news that Android has stopped.
  private func ask<Answer: Sendable>(_ question: @escaping @MainActor () -> Answer) async -> Answer {
    await withCheckedContinuation { continuation in
      RunLoop.main.perform {
        MainActor.assumeIsolated { continuation.resume(returning: question()) }
      }
    }
  }

  /// The attempt can be over by the time the person answers. Then the answer counts for nothing.
  private func askOrigin(
    _ refused: InstanceOrigin.Refused, while isCurrent: @escaping @MainActor () -> Bool
  ) async -> InstanceOrigin.Answer? {
    guard isCurrent() else { return nil }
    let answer: InstanceOrigin.Answer? = await ask {
      guard isCurrent() else { return nil }
      NSApp.activate()
      return Self.originAnswer(Self.originAlert(refused).runModal())
    }
    return isCurrent() ? answer : nil
  }

  static func originAlert(_ refused: InstanceOrigin.Refused) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = InstanceOrigin.title(name: InstanceStore().shownName(of: refused.id))
    alert.informativeText = InstanceOrigin.explanation(refused)
    alert.addActions(choices: [InstanceOrigin.openOriginal, InstanceOrigin.openCopy])
    return alert
  }

  static func originAnswer(_ response: NSApplication.ModalResponse) -> InstanceOrigin.Answer? {
    switch response {
    case .alertFirstButtonReturn: .original
    case .alertSecondButtonReturn: .copy
    default: nil
    }
  }

  /// The second half. It needs nothing from a launcher.
  private func startSwitched() {
    guard let (plan, chosen) = prepared, phase == .stopped, !quitPending,
      switcher.active?.stage == .starting
    else { return }
    prepared = nil
    let token = beginStart()
    settings = chosen
    launch(.success(plan), token: token)
  }

  /// Before anything stopped. The other Android goes on as it was.
  private func failSwitch(_ failure: any Error) {
    guard let active = switcher.active, case .instance(let wanted) = active.target else { return }
    let store = InstanceStore()
    var running: String?
    // One that is stopping has gone by the time anybody reads this.
    if phase != .stopping, case .instance(let id)? = currentOwner { running = store.shownName(of: id) }
    error = LauncherText.cannotReplace(
      own: store.shownName(of: wanted), running: running, problem: failure.localizedDescription)
    dropSwitch()
    onShowLibrary?()
  }

  private func callOffSwitch(_ id: UUID) { if switcher.active?.id == id { dropSwitch() } }

  /// Lets go of the target and tells every launcher that waits for it.
  func dropSwitch(tellsLaunchers: Bool = true) {
    _ = switcher.end()
    switchCheck?.cancel()
    prepared?.plan.cleanUp()
    prepared = nil
    systemRequest.keepOnly(phase == .starting ? currentOwner : nil)
    let requests = switchRequests.values
    switchRequests = [:]
    if tellsLaunchers { for request in requests { answer(request, success: false) } }
    if phase == .stopped { sessionLock = nil }
  }

  /// Called once the engine has gone and everything about it is cleared.
  private func continueSwitch() {
    switch switcher.engineEnded(isQuitting: onTermination != nil) {
    case .nothing: return
    case .drop: dropSwitch()
    case .failed(let target, let replaced):
      if let problem = error, case .instance(let wanted) = target,
        case .instance(let stopped)? = replaced
      {
        let store = InstanceStore()
        error = LauncherText.stoppedForNothing(
          own: store.shownName(of: wanted), stopped: store.shownName(of: stopped), problem: problem)
      }
      dropSwitch()
    case .start:
      // Whoever ended the engine still has to finish with it.
      Task { startSwitched() }
    }
  }

  private nonisolated static func entry(_ id: UUID) throws -> InstanceEntry {
    guard let entry = InstanceStore().entries().first(where: { $0.instance == id }) else {
      throw PlayerError("This Android instance is no longer on this Mac.")
    }
    return entry
  }

  private func answer(_ request: WakeRequest, success: Bool) {
    if waiting[request.pid]?.request == request { waiting[request.pid] = nil }
    if success {
      launcherSessions[request.pid] = record?.id
    } else {
      failed.insert(request.token, of: request.pid)
    }
    tell(success ? Self.wakeReady : Self.startFailed, request)
  }

  private func answerWaitingLaunchers() {
    guard ready, !pauseRequested, !waiting.isEmpty else { return }
    if needsClockSyncBeforeLaunch, clockSession != nil {
      if clockSyncTask == nil { syncClock(forWaitingLaunchers: true) }
      return
    }
    // Launchers ask five times a second until they are answered, which is now.
    checkPanels()
    for held in waiting.values {
      answer(held.request, success: owners[held.request.pid] == currentOwner)
    }
  }

  var canChangeInstance: Bool {
    phase == .stopped && switcher.active == nil && !selectingInstance && !quitPending
      && imageSetup?.installing != true
      && !updates.busy && !updates.flow.isGoingBack
  }

  func selectInstance(_ entry: InstanceEntry) {
    guard canChangeInstance, settings.mode == .managed, entry.instance != settings.selection?.id
    else { return }
    let requested = settings
    let source = imageSetup?.source
    selectingInstance = true
    instanceTasks.start { [self] in
      guard !quitPending else {
        selectingInstance = false
        return
      }
      let result: Result<(settings: RuntimeConfiguration, folder: InstanceFolder)?, any Error>
      do {
        result = .success(
          try await InstanceOrigin.settle { answered in
            try await Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) {
              if let answered { try requested.adopt(answered) }
              return try requested.checkedSelection(entry, source: source)
            }.value
          } ask: { refused in
            await self.askOrigin(refused) { !self.quitPending && self.settings == requested }
          })
      } catch {
        result = .failure(error)
      }
      switch result {
      case .failure(let failure):
        let usage = await InstanceStorageReader.usageForRemoval(entry, state: nil)
        selectingInstance = false
        guard !quitPending, settings == requested else { return }
        error = InstanceText.selectionFailure(failure, usage: usage)
      case .success(nil): selectingInstance = false
      case .success(let checked?):
        selectingInstance = false
        guard canChangeInstance, settings == requested else { return }
        let chosen = checked.settings
        if chosen.images != nil {
          // There is a downloaded package but the engine found no disks.
          guard confirmNewInstance(storageGB: chosen.storageGB), canChangeInstance, settings == requested else { return }
        }
        do {
          try checked.folder.check(entry.folder)
          select(chosen, confirmedSetup: chosen.images == nil ? nil : checked.folder)
        } catch {
          self.error = error.localizedDescription
        }
      }
    }
  }

  func select(_ chosen: RuntimeConfiguration, confirmedSetup: InstanceFolder?) {
    settings = chosen
    diskSetup.approvedFolder = confirmedSetup
  }

  /// Keep Android Ready must leave first setup to the next manual start.
  var canPrepareInBackground: Bool {
    settings.selection != nil && diskSetup.approvedFolder == nil
  }

  func chooseImages(_ images: URL?) {
    guard canChangeInstance, settings.mode == .managed,
      !settings.usesImages(images) || (images == nil && settings.selection != nil)
    else { return }
    let requested = settings
    if settings.selection != nil {
      guard confirmNewInstance(storageGB: requested.storageGB), canChangeInstance, settings == requested else { return }
    }
    var chosen = requested
    chosen.images = images
    chosen.selection = nil
    settings = chosen
  }

  private func confirmNewInstance(storageGB: Int) -> Bool {
    guard settings.storageGB == storageGB else { return false }
    let alert = NSAlert()
    alert.messageText = "Set up Android with an empty data disk?"
    do {
      alert.informativeText = try InstanceText.newInstance(storageGB: storageGB)
    } catch {
      self.error = error.localizedDescription
      return false
    }
    alert.addActions(primary: "Set Up Android")
    NSApp.activate()
    return alert.runModal() == .alertFirstButtonReturn && settings.storageGB == storageGB
  }

  /// `mayAsk` only for a start that a person asked for just now.
  func start(mayAsk: Bool = false) {
    // A switch starts its own target.
    guard phase == .stopped, switcher.active == nil, !quitPending else { return }
    guard !selectingInstance, imageSetup?.installing != true, !updates.busy else {
      onShowLibrary?()
      failWaitingLaunchers()
      return
    }
    let token = beginStart()
    do {
      if settings.mode == .managed,
        let field = RuntimeLabels.Field.allCases.first(where: { invalidNumbers[$0] != nil })
      {
        throw PlayerError(RuntimeLabels.current.invalidNumber(field))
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
    let (manual, firstSetup) = diskSetup.begin(mayAsk: mayAsk, hasLauncher: !waiting.isEmpty)
    func prepare(
      _ answered: InstanceOrigin.Answered? = nil, confirmed: InstanceFolder? = nil
    ) -> Task<RuntimePlan, Error> {
      let worker = Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) {
        if let answered { try requested.adopt(answered) }
        return try requested.prepare(
          cameraAuthorized: cameraAuthorized, source: source, checking: confirmed ?? firstSetup)
      }
      preparing = worker
      return worker
    }
    let first = prepare()
    let current: @MainActor () -> Bool = {
      self.identifier == token && self.phase == .starting && self.settings == requested
    }
    let askOrigin: @MainActor (InstanceOrigin.Refused) async -> InstanceOrigin.Answer? = { refused in
      await self.askOrigin(refused, while: current)
    }
    Task {
      let result: Result<RuntimePlan?, any Error>
      do {
        result = .success(
          try await InstanceOrigin.settle(
            { answered in
              defer { preparing = nil }
              let worker = if let answered { prepare(answered) } else { first }
              return try await worker.value
            }, ask: mayAsk ? askOrigin : nil))
      } catch let question as InstanceTools.NeedsDiskConfirmation {
        let agreed = await diskSetup.confirm(
          requested: { current() && (manual || self.waiting.values.contains(where: \.isRunning)) },
          enqueue: { await self.ask($0) },
          show: { self.confirmNewInstance(storageGB: requested.storageGB) })
        if agreed, current() {
          // Take the instance lock again and recheck the files after the question.
          let retry = prepare(confirmed: question.folder)
          result = await retry.result.map { Optional($0) }
          preparing = nil
        } else {
          result = .success(nil)
        }
      } catch {
        result = .failure(error)
      }
      guard current() else {
        if case .success(let plan?) = result { plan.cleanUp() }
        if identifier == token {
          finish()
          updates.refresh()
        }
        return
      }
      switch result {
      case .success(let plan?):
        diskSetup.approvedFolder = nil
        launch(.success(plan), token: token)
      case .failure(let error): launch(.failure(error), token: token)
      case .success(nil):
        // Cancelled, so there is nothing to report.
        finish()
        updates.refresh()
      }
    }
  }

  private func beginStart() -> UUID {
    let token = UUID()
    identifier = token
    started = .now
    phase = .starting
    stopReason = nil
    exitRecovery = nil
    error = nil
    damagedInstance = nil
    damagedInstanceIsRemovable = false
    bootTime = nil
    graphics = nil
    gpuHasFrame = false
    gpuStallMilliseconds = nil
    return token
  }

  private func launch(_ result: Result<RuntimePlan, Error>, token: UUID) {
    do {
      let plan = try result.get()
      self.plan = plan
      if let selection = plan.selection { settings.selection = selection }
      EngineTrust.isAttached.withLock { $0 = plan.process == nil }
      if let process = plan.process {
        process.terminationHandler = { [weak self] finished in
          let status = finished.terminationStatus
          Task { @MainActor in self?.engineExited(token: token, status: status) }
        }
        try plan.run()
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
          self.stop(.failure(self.connectionFailure(error)))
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

  func checkInstanceAgain() {
    exitRecovery = nil
    damagedInstance = nil
    damagedInstanceIsRemovable = false
    updates.refresh()
  }

  func setAsideAndStartFresh() {
    guard canManageInstance, updates.recovery == nil, let folder = damagedInstance,
      settings.selection?.folder == folder else { return }
    // The new instance comes from the images confirmed here.
    guard let images = settings.images, FileManager.default.fileExists(atPath: images.path) else {
      error = RuntimeLabels.current.missingFolder
      return
    }
    let requested = settings
    let original: InstanceFolder
    do {
      original = try InstanceFolder(folder, allowMissing: true)
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = "Set \(InstanceText.name(of: folder)) aside?"
      alert.informativeText = try InstanceText.setAside(storageGB: requested.storageGB)
      alert.addActions(primary: "Set Aside and Start Fresh")
      guard alert.runModal() == .alertFirstButtonReturn, canManageInstance, updates.recovery == nil,
        settings == requested, damagedInstance == folder else { return }
    } catch {
      self.error = error.localizedDescription
      return
    }
    // Hold the original directory across the question and the engine check.
    selectingInstance = true
    instanceTasks.start { [self] in
      let result = await Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) {
        guard let tools = try requested.instanceTools() else { throw PlayerError(InstanceText.changedInstance) }
        try tools.setAside(folder, checking: original)
      }.result
      selectingInstance = false
      guard settings == requested, !quitPending else { return }
      switch result {
      case .success:
        settings.selection = nil
        start()
      case .failure(let error):
        self.error = error.localizedDescription
        // A refresh may repair the record. Leave any replacement folder untouched.
        if (try? original.check(folder)) != nil { updates.refresh() }
      }
    }
  }

  var canManageInstance: Bool { canManage(nil) }

  /// A set-aside copy has the same original ID and a different folder.
  func instanceInUse(_ entry: InstanceEntry) -> Bool {
    updates.inUse && entry.id == settings.selection?.folder.path
  }

  func canManage(_ row: InstanceEntry?) -> Bool {
    guard canChangeInstance, settings.mode == .managed else { return false }
    if let row { return row.canRemove && !instanceInUse(row) }
    return settings.selection != nil && !updates.inUse
  }

  /// A row names its own folder. Menu commands use the current selection.
  /// Recheck either target and keep starts out until the change finishes.
  func manageInstance(
    row: InstanceEntry? = nil, _ change: @escaping @MainActor (InstanceEntry, String) async throws -> Void
  ) {
    let requested = settings
    guard canManage(row), let path = row?.id ?? settings.selection?.folder.path else { return }
    selectingInstance = true
    instanceTasks.start { [self] in
      defer { selectingInstance = false }
      let entries = await Task.detached(priority: .userInitiated) {
        InstanceStore().entries()
      }.value
      guard settings == requested, let entry = entries.first(where: { $0.id == path }),
        entry.canRemove, row == nil || row == entry else {
        error = InstanceText.changedInstance
        return
      }
      guard !quitPending, !instanceInUse(entry) else { return }
      do {
        try await change(entry, entry.managementName(in: entries))
      } catch {
        self.error = error.localizedDescription
        updates.refresh()
      }
    }
  }

  private(set) var removingAllData = false

  func beginDataRemoval() -> Bool {
    guard canChangeInstance, !updates.busy, !updates.flow.isGoingBack else { return false }
    selectingInstance = true
    removingAllData = true
    hostState.select(nil)
    return true
  }

  func endDataRemoval(quitting: Bool) {
    removingAllData = false
    if !quitting {
      selectingInstance = false
      selectHostState()
    }
  }

  private(set) var removingInstance = false

  func removeInstance(
    _ entry: InstanceEntry, tools: InstanceTools, confirmed: InstanceState, library: LibraryModel
  ) async throws {
    guard phase == .stopped, selectingInstance, !quitPending, !instanceInUse(entry),
      settings.mode == .managed, imageSetup?.installing != true,
      !updates.busy, !updates.flow.isGoingBack
    else { return }
    removingInstance = true
    // Keep the Match this Mac switches from writing the old choices back.
    let selected = entry.instance != nil && settings.selection?.id == entry.instance
    if selected { hostState.select(nil) }
    defer {
      if selected { selectHostState() }
      removingInstance = false
      replyToQuit(true)
    }
    try await Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) {
      try tools.remove(entry, confirmed: confirmed)
    }.value
    // From here on the instance is in the Trash, even if a launcher can't move.
    error = nil
    // Launchers and in-memory sharing choices belong to the live path.
    guard let id = entry.instance else { return }
    camera.forget(id)
    location.forget(id)
    if settings.selection?.id == id { await selectAfterRemoval(of: id) }
    try await library.trashLaunchers(of: entry.folder)
  }

  private func selectAfterRemoval(of id: UUID) async {
    var setup = settings
    setup.images = nil
    setup.selection = nil
    settings = setup
    let source = imageSetup?.source
    let next = await Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) { [setup] in
      for candidate in InstanceStore().entries() where candidate.instance != nil && candidate.instance != id {
        // A download without disks still needs the person's agreement to start fresh.
        if let chosen = try? setup.selecting(candidate, source: source), chosen.images == nil {
          return chosen
        }
      }
      return setup
    }.value
    if settings == setup { settings = next }
  }

  func connectionFailure(_ error: any Error, stopping: Bool = false) -> String {
    plan?.log?.recordConnectionFailure(error)
    return BootFailure.connection(error, labels: .current, stopping: stopping)
  }

  private func connect(_ plan: RuntimePlan, token: UUID) async throws {
    if let channel = plan.channel {
      control = try await firstControl(over: channel, to: plan)
    }
    while control == nil {
      try Task.checkCancellation()
      do {
        control = try EngineControl(route: plan.route)
        break
      } catch EngineError.cannotConnect(_, let code)
        where plan.process != nil && (code == ENOENT || code == ECONNREFUSED)
      {
        try await Task.sleep(for: .milliseconds(150))
      }
    }
    guard let control else { throw EngineError.disconnected }
    let features: Set<String>
    var engineKnown = true
    do {
      features = try await control.features()
    } catch EngineError.replyTooLarge {
      self.error = EngineError.replyTooLarge.localizedDescription
      features = []
      engineKnown = false
    }
    try Task.checkCancellation()
    // An attached guest can reboot without dropping its socket. Watch its
    // primary generation even when the system window is closed.
    let frames = FrameSubscription.requesting(ownsEngine ? [] : [0], features: features)
    if ownsEngine, frames != .all { try ManagedFrameNames.prepare(in: plan.runtime) }
    // Local network access depends only on the engine, even before Android answers.
    if let selection = plan.selection { instanceFeatures = InstanceFeatures.load(selection.id) }
    gates = RuntimeGates(engine: features, image: [], engineKnown: engineKnown)
    hasControl = true
    if features.contains(OutputLevel.feature) { updateOutput(read: true) }
    // Keep any stream request that arrives before the guest service is ready.
    if plan.camera != nil, features.contains("camera-facing"), let selection = plan.selection {
      camera.connect(instance: selection.id, route: plan.route, camera: plan.camera)
    }
    let initial = try EngineEvents(route: plan.route, frames: frames)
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
              do { _ = try await control.features() }
              catch EngineError.replyTooLarge {
                // The engine answered the liveness check. No new features are trusted.
                self?.error = EngineError.replyTooLarge.localizedDescription
              }
              do {
                events = try EngineEvents(route: plan.route, frames: frames)
                // A replay of the same primary layout is not a guest reboot.
                self?.attachedPrimaryGeneration = nil
                if features.contains(OutputLevel.feature) { self?.updateOutput(read: true) }
                break
              } catch EngineError.cannotConnect { continue }
            }
          }
        }
      } catch {
        guard let self, self.identifier == token, !Task.isCancelled else { return }
        if let process = plan.process, !process.isRunning || self.phase == .stopping { return }
        self.stop(.failure(self.connectionFailure(error)))
      }
    }
    phase = .waitingForAndroid
    let owner = Self.owner(of: plan)
    let systemFor = systemRequest.take(for: owner, switchingTo: switcher.active?.target) { pid in
      owners[pid] == owner && launchers[pid]?.isTerminated == false
    }
    let isAwaited = waiting.values.contains { owners[$0.request.pid] == owner }
    if !ownsEngine && (isAwaited || systemFor != nil) { togglePause() }
    if systemFor != nil { onShowSystem?() }
    let id = UUID()
    // Only a published session keeps this. Whatever ends the start before that
    // also drops the route and its hold on the channel.
    let route = plan.channel.map { SessionRoutes.Registration(.passed($0), for: id.uuidString) }
    defer { withExtendedLifetime(route) {} }
    if let channel = plan.channel {
      stallWarning.begin(id)
      host = try LauncherHost(
        session: id, owner: Self.owner(of: plan), channel: channel, control: control
      ) { [weak self] operation in
        guard let self else { return }
        Task { @MainActor in
          self.apply(self.stallWarning.report(operation, in: id, over: self.error))
        }
      }
    }
    let session = SessionRecord(
      id: id, runtime: plan.runtime, instance: plan.selection?.id,
      refreshRate: ownsEngine ? settings.refreshRate : nil, service: host?.name)
    let listFailure = "Emulatte couldn’t read the app list from Android. It will try again."
    var reportedLibraryFailure = false
    while true {
      try Task.checkCancellation()
      do {
        let result = try await Self.sortedLibrary(initialLibrary(session.guest))
        // Before launchers hear of the session, because their first connection
        // depends on it. This takes 5 seconds at most, and they can ask again.
        await host?.learnImage()
        try Task.checkCancellation()
        guard identifier == token, plan.process?.isRunning != false else { return }
        try session.publish()
        record = session
        sessionRoute = route
        publishMute()
        if reportedLibraryFailure, self.error == listFailure { self.error = nil }
        replaceLibrary(result)
        bootTime = started.duration(to: .now)
        phase = .running
        // Its launchers ask again and are answered below.
        if switcher.connected(Self.owner(of: plan)) { switchRequests = [:] }
        clipboard.connect(session, instance: instance) { [weak self] app in
          guard let self else { return false }
          let pid = app.processIdentifier
          return self.launcherSessions[pid] == session.id && self.launchers[pid] == app
        }
        clockSession = GuestClockSession(guest: session.guest)
        needsClockSyncBeforeLaunch = false
        syncClock()
        hostState.connect(session.guest)
        if ownsEngine {
          watchPanels(of: session, control: control)
          microphone.connect { [log = plan.log] on, answered in
            control.post(.microphone(on)) { result in
              if case .failure(let error) = result { log?.recordConnectionFailure(error) }
              answered(result)
            }
          }
          location.attach(control: control, guest: session.guest, instance: instance)
        }
        onReady?(session)
        answerWaitingLaunchers()
        pauseIfIdle()
        if ownsEngine { updates.guestReady(session.guest, control: control) }
        if let selection = plan.selection {
          let identity = plan.snapshot?.imageIdentity
          var cached = instanceFeatures.cachedImage(
            for: identity, pending: plan.snapshot?.state.kind == .pending)
          let image: Set<String>?
          do {
            image = try await session.guest.imageFeatures()
          } catch {
            guard !Task.isCancelled, record?.id == session.id else { return }
            self.error = error.localizedDescription
            cached = []
            image = nil
          }
          guard !Task.isCancelled, record?.id == session.id else { return }
          if let image {
            instanceFeatures.image = image
            instanceFeatures.imageIdentity = identity
            do { try instanceFeatures.save(selection.id) }
            catch { self.error = error.localizedDescription }
          }
          gates = RuntimeGates(engine: features, image: image ?? cached, engineKnown: engineKnown)
          if gates.camera {
            if plan.camera == nil {
              camera.connect(instance: selection.id, route: plan.route, camera: nil)
            }
            camera.setRunning(ready)
          } else {
            camera.disconnect()
          }
        }
        return
      } catch GuestError.replyTooLarge, GuestError.invalidReply {
        // Keep the engine and its windows while the normal startup poll retries.
        guard identifier == token, !Task.isCancelled else { return }
        if !reportedLibraryFailure {
          reportedLibraryFailure = true
          self.error = listFailure
        }
      } catch GuestError.unavailable {
        // The guest starts listening after Android unlocks the primary user.
      } catch GuestError.transport(let code)
        where [ENOENT, ECONNRESET, ECONNREFUSED, ECONNABORTED, ENOTCONN, EPIPE, ETIMEDOUT, EAGAIN]
        .contains(code)
      {
        // The engine can be reachable before the vsock device is ready.
      }
      // Android listens only once it is unlocked, so keep asking. The 500 ms is a guess.
      try await Task.sleep(for: .milliseconds(500))
    }
  }

  /// Open windows may go on, so this stops nothing. The library shows it with its
  /// button to Android Runtime, where Android stops and starts.
  private func apply(_ change: StallWarning.Change) {
    switch change {
    case .none: break
    case .show(let text):
      error = text
      onShowLibrary?()
    case .clear: error = nil
    }
  }

  /// Waits for as long as the engine takes to set up its devices.
  private func firstControl(
    over channel: EngineChannel, to plan: RuntimePlan
  ) async throws -> EngineControl {
    do {
      return EngineControl(try await channel.connected(.control))
    } catch EngineError.disconnected {
      // An engine that refuses to start closes the channel first. Its exit status
      // says why, so leave the news to `engineExited` if it comes.
      for _ in 0..<100 where plan.process?.isRunning == true {
        try await Task.sleep(for: .milliseconds(100))
      }
      throw EngineError.disconnected
    }
  }

  // Launchers observe the manager's defaults. A new session never inherits
  // a menu title from a previous session, even after a crash.
  private func publishMute() {
    guard let id = record?.id, let output else { return }
    UserDefaults.standard.set([id.uuidString: output.acknowledged.muted], forKey: Self.speakerKey)
  }

  func toggleMute() {
    if let output { changeOutput(.mute(!output.wanted.muted)) }
  }

  func changeOutput(_ change: OutputLevel.Change) {
    guard output != nil, phase != .stopping else { return }
    RecoveredSettings.withUserAction { output?.select(change, for: runningInstanceID) }
    updateOutput()
  }

  private func reportSoundFailure(_ failure: Error) {
    let reason = connectionFailure(failure)
    guard !reportedOutputFailure else { return }
    reportedOutputFailure = true
    error = "Couldn’t update Android sound. \(reason)"
    onShowLibrary?()
  }

  // A timeout can leave an unanswered command at the head of the reply queue.
  // Keep sound on its own connection so we can ask again on a fresh socket.
  private func updateOutput(read: Bool = false) {
    guard let plan, phase != .stopping else { return }
    if read { readOutput = true }
    guard outputWorker == nil else { return }
    outputWorker = Task {
      var recovering: AndroidOutput?
      defer { if !Task.isCancelled { outputWorker = nil } }
      while !Task.isCancelled {
        if readOutput {
          readOutput = false
          do {
            let sound = try EngineControl(route: plan.route)
            let level = try await sound.outputLevel()
            try Task.checkCancellation()
            outputControl = sound
            var current = recovering ?? output ?? AndroidOutput(level)
            current.refresh(level)
            output = current
            recovering = nil
            publishMute()
          } catch {
            guard !Task.isCancelled else { return }
            reportSoundFailure(error)
            return
          }
        }
        guard let sound = outputControl, let change = output?.next else { return }
        do {
          try await sound.changeOutput(change)
          try Task.checkCancellation()
          output?.finish(.accepted)
          if case .mute = change { publishMute() }
        } catch {
          guard !Task.isCancelled else { return }
          if case EngineError.rejected = error {
            output?.finish(.refused, for: runningInstanceID)
          } else {
            // The engine may have applied the change. Hide stale controls
            // until it tells us what it did. Keep later choices in order.
            recovering = output
            recovering?.finish(.unknown)
            output = nil
            outputControl = nil
            UserDefaults.standard.removeObject(forKey: Self.speakerKey)
            readOutput = true
          }
          reportSoundFailure(error)
        }
      }
    }
  }

  private func saveFeatures(_ id: UUID, change: (inout InstanceFeatures) -> Void) {
    var next = instanceFeatures
    change(&next)
    do {
      try next.save(id)
      instanceFeatures = next
    } catch {
      self.error = error.localizedDescription
    }
  }

  func setReturnFreeMemory(_ enabled: Bool) {
    guard gates.memoryReturn, let selection = plan?.selection else { return }
    saveFeatures(selection.id) { $0.returnFreeMemory = enabled }
  }

  func setLocalNetwork(_ allowed: Bool) {
    guard gates.localNetworkGuard, let selection = plan?.selection else { return }
    saveFeatures(selection.id) { $0.allowLocalNetwork = allowed }
  }

  /// A guest can restart while vsock is connecting. Only repeat the
  /// read-only startup call, never a user operation such as an install.
  private func initialLibrary(_ guest: GuestClient) async throws -> GuestClient.Library {
    // Or a dead connection would wait out the 60 s limit for replies. The 10 s is a guess.
    try await withDeadline(.seconds(10), throwing: GuestError.unavailable) { try await guest.list() }
  }

  private nonisolated static func sortedLibrary(_ result: GuestClient.Library) async -> GuestClient.Library {
    await Task.detached(priority: .userInitiated) {
      let apps = GuestApp.distinctComponents(in: result.apps)
        .sorted(by: GuestApp.inLibraryOrder)
      return (result.sdk, apps, result.installPrompt)
    }.value
  }

  private func replaceLibrary(_ result: GuestClient.Library) {
    sdk = result.sdk
    supportsInstallPrompt = result.installPrompt
    library = result.apps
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
    let result: Result<GuestClient.Library, Error>
    do { result = .success(try await Self.sortedLibrary(record.guest.list())) } catch { result = .failure(error) }
    try Task.checkCancellation()
    guard record.id == self.record?.id, request == latestRefresh else { throw CancellationError() }
    replaceLibrary(try result.get())
  }

  private func receive(_ event: EngineEvent) {
    switch event {
    case .replyTooLarge:
      self.error = EngineError.replyTooLarge.localizedDescription
    case .layout(let layout):
      // With an external engine the same socket survives a guest reboot.
      // The first primary layout then starts the generation counter over.
      if !ownsEngine, layout.display == 0 {
        if let previous = attachedPrimaryGeneration, layout.generation <= previous, record != nil {
          stop(.failure("The external Android guest restarted. Connect again to open its new session."))
          return
        }
        attachedPrimaryGeneration = layout.generation
      }
      if let pid = plan?.process?.processIdentifier,
        layout.sharedMemoryName == "/avo.\(pid).\(layout.display).\(layout.generation)"
      {
        frameNames.insert(layout.sharedMemoryName)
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
    case .other("identity replaced") where gates.instanceIdentity: updates.identityReplaced()
    case .other(let line) where BootMilestones(event: line) != nil:
      if let milestone = BootMilestones(event: line) { updates.milestone(milestone) }
    case .other("disk full on") where diskWarning == nil:
      let message = InstanceStorage.diskFullMessage(stopping: phase == .stopping)
      diskWarning = message
      // While Android stops, the runtime page shows this. An alert could block a quit.
      if error == nil || panelNotice.isShown(as: error), phase != .stopping { error = message }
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
      microphone.setRunning(false)
      location.suspend()
    } else {
      needsClockSyncBeforeLaunch = true
      syncClock()
      hostState.resume()
      microphone.setRunning(true)
      location.resume()
    }
    if !paused || !pauseRequested { onPause?(paused) }
  }

  /// For the Pause and Resume buttons. Android then stays awake after a resume
  /// until an app has been closed.
  func togglePauseByHand() {
    let resuming = canResume
    if resuming { pauseTarget?.focusWindow() }
    togglePause()
    if resuming { background.handle(.resumedByUser, session: self) }
  }

  func togglePause() {
    guard let control, !pauseRequested,
      phase == .running || phase == .paused || phase == .waitingForAndroid
    else { return }
    let resuming = phase != .running
    pauseTarget = resuming ? .resuming : .pausing
    if !resuming {
      // A resume can already carry the user's request to stay awake.
      background.reset(keepingLastAppClose: true)
      camera.setRunning(false)
      clipboard.setPaused(true)
      cancelClockSync()
      hostState.pause()
      microphone.setRunning(false)
      location.suspend()
      onPause?(true)
      notify(Self.willPause)
    }
    let token = identifier
    // Enqueue now so stop() cannot send its resume ahead of this pause.
    control.post(resuming ? .resume : .pause) { [weak self] result in
      Task { @MainActor in
        guard let self, self.identifier == token, self.phase != .stopping else { return }
        self.pauseCompleted(result)
      }
    }
  }

  private func pauseCompleted(_ result: Result<Void, EngineError>) {
    guard let transition = pauseTarget else { return }
    let resuming = transition == .resuming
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
          microphone.setRunning(true)
          location.resume()
        }
      }
      error = connectionFailure(failure)
      // The request can come from the menu bar while the library is closed.
      onShowLibrary?()
      if resuming { failWaitingLaunchers() }
      // Asking for the pause cancelled any sync that was under way.
      if phase == .running { syncClock() }
    }
    pauseTarget = nil
    if transition.shouldResume(
      phase: phase, waiting: waiting.keys, isRunning: { waiting[$0]?.isRunning == true })
    {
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
    guard agrees(to: warning) else { return false }
    // Android can end or restart under the question. A quit covers the new session too.
    return ending == .quit || identifier == token
  }

  private func agrees(to warning: AndroidLifecycle.Warning) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = warning.title
    alert.informativeText = warning.detail
    alert.addActions(destructive: warning.proceed, cancel: warning.cancel)
    // The request can come from the menu bar while another app is in front.
    NSApp.activate()
    return alert.runModal() == .alertFirstButtonReturn
  }

  /// For a quit that `confirm` has allowed.
  func stopToQuit() { stop(.quit) }

  /// For every Stop, Disconnect and Cancel in the app and its menus.
  func requestStop() {
    let boot = phase == .starting || phase == .waitingForAndroid ? plan?.process : nil
    guard confirm(.stop) else { return }
    stop(.requested, confirmedBoot: boot)
  }

  /// Ends Android so that the app can go back from an update. The person has
  /// already agreed to lose what the new version wrote.
  func endForUpdate() { stop(.goBack) }
  func endForReplacement() { stop(.replaced) }

  /// Shows a message about the last exit once the update flow has let it pass.
  func report(_ message: String) {
    guard phase == .stopped else { return }
    error = message
    onShowLibrary?()
  }

  private func stop(_ reason: UpdateFlow.Stop, confirmedBoot: Process? = nil) {
    guard phase != .stopped, phase != .stopping else { return }
    // First, or it would show up as soon as the lines below clear an error.
    forgetPanels()
    stopReason = reason
    if case .failure(let message) = reason { error = message }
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
      // A connection failure or automatic recovery can also end a boot. Only
      // the user who confirmed stopping this engine can authorize escalation.
      if process === confirmedBoot {
        EngineExit.request(process)
      } else {
        EngineExit.terminate(process)
      }
      return
    }
    let token = identifier
    stopping = Task {
      defer { engine?.close() }
      do {
        try await client.shutdown(resuming: engine)
      } catch {
        guard identifier == token, process.isRunning, !Task.isCancelled else { return }
        self.error =
          "Android could not confirm shutdown. \(connectionFailure(error, stopping: true)) You can wait or force it to stop."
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
    alert.addActions(destructive: "Force Stop", cancel: "Keep Waiting")
    let result = alert.runModal()
    guard phase == .stopping, plan?.process === process, process.isRunning else { return }
    if result == .alertFirstButtonReturn {
      stopReason = .requested
      stopping?.cancel()
      EngineExit.request(process)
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
    forgetPanels()
    apply(stallWarning.end(over: error))
    outputWorker?.cancel()
    outputControl = nil
    reportedOutputFailure = false
    outputWorker = nil
    readOutput = false
    if output != nil { UserDefaults.standard.removeObject(forKey: Self.speakerKey) }
    output = nil
    gates = RuntimeGates(engine: [], image: [])
    instanceFeatures = InstanceFeatures()
    spaceReturnNotice = nil
    camera.disconnect()
    connection?.cancel()
    cancelClockSync()
    clipboard.disconnect()
    clockSession = nil
    hostState.disconnect()
    needsClockSyncBeforeLaunch = false
    microphone.disconnect()
    location.detach()
    connection = nil
    record?.withdraw()
    notify(Self.sessionEnded)
    sessionRoute = nil
    record = nil
    host?.stop()
    host = nil
    onStop?()
    control = nil
    hasControl = false
    pauseTarget = nil
    background.reset()
  }

  private func engineExited(token: UUID, status: Int32) {
    guard identifier == token else { return }
    // Before the reason for the exit is chosen, which can be an earlier error.
    forgetPanels()
    apply(stallWarning.end(over: error))
    let lastError = plan?.log?.lastError
    plan?.recordEngineExit(status: status, lastError: lastError)
    let refusal = EngineRefusal(status: status, lastError: lastError)
    // An update that waits decides what follows a failed start. See UpdateFlow.
    let ownedEngine = ownsEngine
    let updating = updates.flow.needsExitState && ownedEngine
    let stop = onTermination == nil ? stopReason : .quit
    let androidRan = record != nil || updates.milestones.contains(.start)
    // The connection can close before the renderer reports why startup failed.
    let rendererFailedBeforeBoot = updating && status == 75 && !androidRan
    let restart =
      status == 77 && record != nil && phase != .stopping && onTermination == nil && !updating
    if let failure = BootFailure.message(
      refusal, wasRunning: record != nil, canChooseKey: RuntimeLabels.current.development)
    {
      error = failure
      // Its disks need the engine and images they were made with, or a fresh start.
      if status == 79 { damagedInstance = plan?.instance }
    } else if let refused = InstanceText.refusedStart(refusal) {
      exitRecovery = InstanceRecovery(refusal)
      error = refused
    } else if !restart, phase != .stopping || rendererFailedBeforeBoot, status != 0 || record == nil {
      switch status {
      case 0:
        error = "Android stopped before it was ready. \(RuntimeLabels.retryStart)"
      case 77:
        error = "Android requested a restart. Start Android again."
      case 75:
        if settings.renderer != nil {
          error = "The GPU renderer failed. Check the renderer folder or clear it to try software rendering."
        } else if settings.softwareRendering {
          error = "Android graphics stopped working. \(RuntimeLabels.retryStart)"
        } else {
          error = RuntimeLabels.current.graphicsFailure
        }
      case 76:
        error =
          "Android requested a factory reset. Emulatte stopped Android. Check your backup before restarting."
      case 70:
        error =
          "Android stopped because a virtual CPU failed. \(RuntimeLabels.restartMac)"
      default:
        error =
          "Android stopped unexpectedly (status \(status)). \(RuntimeLabels.retryStart)"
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
    let usual: String?
    switch stop {
    case .failure(let message): usual = error ?? message
    case nil: usual = error
    default: usual = nil
    }
    error = nil
    finish()
    updates.engineExited(refusal, stop: stop, androidRan: androidRan, usual: usual)
  }

  private func failWaitingLaunchers() {
    for held in waiting.values { answer(held.request, success: false) }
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
      // An engine from before `private-sound` kept what Android played under
      // this name and never told a newer app. One that was killed left it.
      _ = shm_unlink("/avo.\(process.processIdentifier).audio")
    }
    frameNames.removeAll()
    // One for the target of a switch still waits for that Android.
    if switcher.active == nil { systemRequest.forget() }
    attachedPrimaryGeneration = nil
    EngineTrust.isAttached.withLock { $0 = false }
    plan?.cleanUp()
    plan = nil
    selectHostState()
    // A switch keeps the lock, or another copy of Emulatte could start in between.
    if switcher.active == nil { sessionLock = nil }
    library.removeAll()
    graphics = nil
    phase = .stopped
    continueSwitch()
    if error != nil, onTermination == nil { onShowLibrary?() }
    replyToQuit(true)
  }

  private func hostClockOrWakeChanged(_ name: Notification.Name) {
    if name == .NSSystemTimeZoneDidChange { NSTimeZone.resetSystemTimeZone() }
    guard ready, record != nil else { return }
    if name == NSWorkspace.didWakeNotification {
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

  private nonisolated static func microphoneAccess() -> CameraAccess {
    let usage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String
    guard usage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
      return .missingDescription
    }
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return .authorized
    case .notDetermined: return .undetermined
    default: return .denied
    }
  }

  @objc private func becameActive() {
    camera.refresh()
    microphone.refresh()
  }
}

#if DEBUG
  extension RuntimeManager {
    func setLibraryForLayoutTest(phase: Phase, apps: [GuestApp]) {
      self.phase = phase
      library = apps
    }
  }
#endif
