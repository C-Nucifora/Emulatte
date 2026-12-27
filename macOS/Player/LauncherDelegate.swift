import AppKit
import AppLaunchers
import EngineClient
import Lifecycle
import PlayerCore

/// Runs in the process of an Android app's own bundle. It owns its window,
/// Dock tile and display lease. The library alone owns the VM.
@MainActor
final class LauncherDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate,
  NSMenuItemValidation, NSMenuDelegate
{
  private let app: GuestApp
  /// The only Android that this launcher opens, from its signed Info.plist.
  private let owner: LauncherOwner
  private var controller: DisplayWindow?
  /// The only way to the engine, unless that has named sockets.
  private var link: ManagerLink?
  /// Which link that is. The news of an older one's end can come late.
  private var linkID: UUID?
  /// A link that ends now gets one successor, so its end doesn't quit this launcher.
  private var opensAgain = false
  private var sessionRoute: SessionRoutes.Registration?
  private var pending: Task<Void, Never>?
  private var waiting: NSWindow?
  private var terminating = false
  private var quitting = false
  private enum Reply {
    case ready, failed
    /// What runs, if stopping it would let this app open.
    case otherAndroid(running: UUID, boot: UUID)
    /// Emulatte is set to use the other kind of engine.
    case otherConnection
    case switching(to: UUID)
  }
  private var wakeReply: AsyncStream<Reply>.Continuation?
  var silence = ManagerSilence()
  private var waitingText: NSTextField?
  private var manager: NSRunningApplication?
  private var sessionID: UUID?
  let alignmentMenu = ControlsAlignmentMenu()
  let muteItem = NSMenuItem(title: "", action: #selector(LauncherDelegate.setMute(_:)), keyEquivalent: "")
  private var reopenAfterClose = false

  private var relaunch = LoginRelaunch()
  /// The manager's settings. Another process's changes arrive through KVO.
  private let managerDefaults = UserDefaults(suiteName: PlayerPaths.identifier)

  init(app: GuestApp, owner: LauncherOwner) {
    self.app = app
    self.owner = owner
  }

  private func isOwn(_ record: SessionRecord) -> Bool {
    owner == (record.instance.map(LauncherOwner.instance) ?? .attached)
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    muteItem.target = self
    muteItem.isHidden = true
    managerDefaults?.addObserver(
      self, forKeyPath: RuntimeManager.speakerKey, options: [], context: nil)
    updateRelaunch()
    managerDefaults?.addObserver(
      self, forKeyPath: BackgroundActivity.keepReadyKey, options: [], context: nil)
  }

  nonisolated override func observeValue(
    forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?,
    context: UnsafeMutableRawPointer?
  ) {
    Task { @MainActor in
      if keyPath == RuntimeManager.speakerKey { updateMute() } else { updateRelaunch() }
    }
  }

  private func updateRelaunch() {
    let keepReady = managerDefaults?.bool(forKey: BackgroundActivity.keepReadyKey) == true
    switch relaunch.update(keepReady: keepReady) {
    case .disable: NSApp.disableRelaunchOnLogin()
    case .enable: NSApp.enableRelaunchOnLogin()
    case nil: break
    }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    installMenus(name: app.label)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(managerExited(_:)),
      name: NSWorkspace.didTerminateApplicationNotification,
      object: nil)
    let args = CommandLine.arguments
    if let flag = args.firstIndex(of: "--session") {
      guard flag + 1 < args.count, let expected = UUID(uuidString: args[flag + 1]),
        let record = SessionRecord.current(), record.id == expected, isOwn(record)
      else {
        NSApp.terminate(nil)
        return
      }
      sessionID = expected
    }
    beginLaunch()
  }

  private func beginLaunch() {
    // A copy has the same identity, so nothing below may act on it. The manager
    // would refuse it without a word.
    guard
      AppLauncher.isInPlace(
        Bundle.main.bundleURL, owner: owner, package: app.package, activity: app.activity,
        in: PlayerPaths.launchers)
    else {
      RunLoop.main.perform { [self] in
        MainActor.assumeIsolated {
          let alert = NSAlert()
          alert.messageText = "Cannot open \(app.label)"
          alert.informativeText = LauncherText.misplaced(app: app.label)
          NSApp.activate()
          alert.runModal()
          NSApp.terminate(nil)
        }
      }
      return
    }
    if case .instance(let id) = owner, !InstanceStore().exists(id) {
      // After this callback, for the reason given at the other alert below.
      // The question can stay open for long, so say now which bundle it is about.
      let opened = OpenedBundle(Bundle.main.bundleURL)
      RunLoop.main.perform { [self] in
        MainActor.assumeIsolated { offerRemoval(of: opened, from: id) }
      }
      return
    }
    let center = DistributedNotificationCenter.default()
    center.removeObserver(self)
    let request = RuntimeManager.WakeRequest(session: sessionID)
    // Keep validation cancellable even if the app list or display query stalls.
    let spinner = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
      guard let self, self.controller == nil, !self.terminating else { return }
      self.showWaiting()
    }
    pending = Task { [self] in
      defer { spinner.cancel() }
      do {
        let record = try await findSession(request)
        sessionID = record.id
        updateMute()
        center.addObserver(
          self, selector: #selector(ended(_:)), name: RuntimeManager.sessionEnded,
          object: record.id.uuidString)
        center.addObserver(
          self, selector: #selector(willPause(_:)), name: RuntimeManager.willPause,
          object: record.id.uuidString)
        center.addObserver(
          self, selector: #selector(pauseCancelled(_:)), name: RuntimeManager.pauseCancelled,
          object: record.id.uuidString)
        let lease: DisplayLease
        if let service = record.service {
          lease = try await openPanel(through: service, of: record)
        } else {
          let apps = try await record.guest.list().apps
          guard apps.contains(where: { $0.id == app.id }) else {
            throw PlayerError("\(app.label) is no longer installed in this Android image.")
          }
          lease = try await Self.takeLease(of: record) {
            Set(try await record.guest.displays().map(\.port))
          }
        }
        let route = record.route
        let control = EngineControl(try await route.connect(.control))
        try Task.checkCancellation()
        let display = DisplayWindow(
          runtime: record.runtime, route: route, control: control,
          managed: record.refreshRate != nil, title: app.label,
          lease: lease, refreshRate: record.refreshRate, link: link)
        display.sessionPublished(record.id)
        display.onClose = { [weak self] in self?.finished() }
        display.onUnlockNeeded = { [weak self] in self?.openSystem(nil) }
        controller = display
        dismissWaiting()
        display.open(app, guest: record.guest)
        NSApp.activate()
      } catch is CancellationError {
        return
      } catch {
        spinner.cancel()
        if Task.isCancelled || terminating { return }
        if let record = SessionRecord.current(), record.id == sessionID, record.refreshRate != nil {
          EngineLog.recordWindowFailure(error, in: record.runtime)
        }
        dismissWaiting()
        // A modal loop inside this task would hold up the main queue, and with it
        // the news that the manager has quit.
        RunLoop.main.perform { [self] in
          MainActor.assumeIsolated {
            let alert = NSAlert()
            alert.messageText = "Cannot open \(app.label)"
            alert.informativeText = BootFailure.connection(error, labels: .current)
            alert.runModal()
            finished()
          }
        }
      }
    }
  }

  private static func takeLease(
    of record: SessionRecord, ports: () async throws -> Set<Int>
  ) async throws -> DisplayLease {
    try await DisplayLease.take(session: record.id) {
      let ports = try await ports()
      guard SessionRecord.current()?.id == record.id else {
        throw PlayerError("The Android session ended.")
      }
      return ports
    }
  }

  /// Opens the link and gets the panel, with a second try if the manager lets go of the
  /// first before that.
  private func openPanel(
    through service: String, of record: SessionRecord
  ) async throws -> DisplayLease {
    defer { opensAgain = false }
    return try await PanelStart.run(
      open: { isLast in
        opensAgain = !isLast
        return try await openLink(to: service, of: record)
      },
      panel: { link in
        let lease = try await Self.takeLease(of: record) { try await link.occupiedPanels() }
        // The manager finds the panel by the lock, so it has to come first.
        try await link.request(.panel)
        return lease
      },
      reset: {
        closeLink()
        // Android has stopped, and that is why. Then this quits as it always does.
        guard SessionRecord.current()?.id == record.id else {
          quit()
          throw CancellationError()
        }
      })
  }

  /// Asks the manager for this launcher's own way to Android.
  private func openLink(to service: String, of record: SessionRecord) async throws -> ManagerLink {
    let manager = record.manager
    let isManager: @Sendable (audit_token_t) -> Bool = { token in
      token.process == manager
        && EngineTrust.isManager(token, launcher: Bundle.main.infoDictionary)
    }
    // Waits while the manager checks this launcher's files.
    let descriptor = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<OwnedDescriptor, any Error>) in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(
          with: Result {
            do {
              return try ConnectionService.connect(
                to: service, within: LinkLimits.handshake, isManager: isManager)
            } catch TransferError.timedOut {
              throw PlayerError(LauncherText.noAnswer)
            }
          })
      }
    }
    try Task.checkCancellation()
    let session = record.id
    let id = UUID()
    let link = ManagerLink(descriptor) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor in
        // Closed by the manager. One that this launcher closed is no longer its own.
        guard self.linkID == id, !self.opensAgain, self.sessionID == session else { return }
        self.quit()
      }
    }
    self.link = link
    linkID = id
    sessionRoute = SessionRoutes.Registration(.passed(link), for: session.uuidString)
    return link
  }

  private func closeLink() {
    let old = link
    link = nil
    linkID = nil
    old?.close()
    sessionRoute = nil
  }

  private static func openManager() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: PlayerPaths.identifier)
      .first { !$0.isTerminated }
  }

  private func findSession(_ first: RuntimeManager.WakeRequest) async throws -> SessionRecord {
    var request = first
    var reply = try await wake(request)
    while true {
      switch reply {
      case .ready:
        guard let record = SessionRecord.current(), isOwn(record),
          record.manager == self.manager?.processIdentifier,
          request.session == nil || request.session == record.id
        else { throw PlayerError("The Android session ended.") }
        return record
      case .failed:
        // The manager owns the startup error or configuration screen.
        NSApp.terminate(nil)
        throw CancellationError()
      case .switching(let target):
        throw PlayerError(
          LauncherText.switching(app: app.label, to: InstanceStore().shownName(of: target)))
      case .otherConnection:
        switch owner {
        case .instance(let id):
          throw PlayerError(
            LauncherText.usesRunningEngine(app: app.label, own: InstanceStore().shownName(of: id)))
        case .attached: throw PlayerError(LauncherText.needsRunningEngine(app: app.label))
        }
      case .otherAndroid(let running, let boot):
        guard case .instance(let id) = owner else { throw CancellationError() }
        switch await confirmReplacing(running, boot: boot, with: id) {
        case .declined:
          NSApp.terminate(nil)
          throw CancellationError()
        case .agreed:
          try Task.checkCancellation()
          // From here on the manager sees to it, even if this launcher closes.
          request = RuntimeManager.WakeRequest(session: nil, replacing: boot)
          reply = try await wake(request)
        case .overtaken(let news):
          try Task.checkCancellation()
          // Its own Android runs, or the question has to name another one.
          request = RuntimeManager.WakeRequest(session: nil)
          reply = news
        }
      }
    }
  }

  private enum Decision {
    case agreed, declined
    /// What the manager says now, which the question no longer fits.
    case overtaken(Reply)
  }

  /// Another launcher can bring this instance up, or the Android in the question
  /// can stop or restart. So keep asking the manager meanwhile, without consent
  /// to stop anything, and close the question once it is out of date. A sheet
  /// leaves the event loop alone, so that news arrives as it does without one.
  private func confirmReplacing(_ running: UUID, boot: UUID, with own: UUID) async -> Decision {
    let store = InstanceStore()
    let alert = Self.alert(
      LauncherText.replace(
        app: app.label, own: store.shownName(of: own), running: store.shownName(of: running)))
    showWaiting()
    guard let waiting else { return .declined }
    // The manager can quit during the question, and then this has to quit too.
    alert.window.preventsApplicationTerminationWhenModal = false
    NSApp.activate()
    let watch = Task { () -> Reply? in
      let reply = try? await wake(
        RuntimeManager.WakeRequest(session: nil),
        ignoring: { reply in
          switch reply {
          case .otherAndroid(_, let current): current == boot
          // That switch has not finished. Its end says what to do.
          case .switching: true
          default: false
          }
        })
      guard let reply, !Task.isCancelled else { return nil }
      alert.endSheet()
      return reply
    }
    let response = await alert.beginSheetModal(for: waiting)
    watch.cancel()
    // It uses the same notifications as the next request.
    if let reply = await watch.value { return .overtaken(reply) }
    return response == .alertFirstButtonReturn ? .agreed : .declined
  }

  private static func alert(_ question: LauncherText.Question) -> NSAlert {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = question.title
    alert.informativeText = question.detail
    alert.addActions(destructive: question.proceed)
    return alert
  }

  private static func run(_ alert: NSAlert) -> Bool {
    NSApp.activate()
    return alert.runModal() == .alertFirstButtonReturn
  }

  /// Its instance is gone, so no answer from the manager could open it.
  private func offerRemoval(of opened: OpenedBundle?, from instance: UUID) {
    if Self.run(Self.alert(LauncherText.gone(app: app.label))) {
      do {
        // The manager still has it on its list, and tries again if this fails halfway.
        guard let opened else { throw AppLauncherError.changed }
        // The instance can have come back during the question.
        let launcher = try AppLauncher.trash(
          opened, owner: owner, package: app.package, activity: app.activity,
          in: PlayerPaths.launchers, isCurrent: { !InstanceStore().exists(instance) })
        // These preferences are this process's own, which a suite name can't open.
        // A duplicate beside this launcher has the same ones.
        if launcher.isLast {
          try LibraryModel.forgetPlacement(
            appID: launcher.appID, bundleID: launcher.bundleID, defaults: .standard)
        }
      } catch {
        let alert = NSAlert()
        alert.messageText = "Couldn’t move the launcher to the Trash"
        alert.informativeText = error.localizedDescription
        alert.runModal()
      }
    }
    NSApp.terminate(nil)
  }

  private func wake(
    _ request: RuntimeManager.WakeRequest, ignoring isOld: (Reply) -> Bool = { _ in false }
  ) async throws -> Reply {
    // This also covers a manager that never finishes launching.
    silence.heard()
    let clock = Task {
      while !Task.isCancelled {
        updateWaitingText()
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      }
    }
    defer { clock.cancel() }
    let workspace = NSWorkspace.shared
    let id = PlayerPaths.identifier
    if let current = SessionRecord.current(),
      let existing = NSRunningApplication(processIdentifier: current.manager),
      existing.bundleIdentifier == id
    {
      manager = existing
    } else if request.session != nil {
      throw PlayerError("The Android session ended.")
    } else if let existing = Self.openManager() {
      manager = existing
    } else {
      guard let url = workspace.urlForApplication(withBundleIdentifier: id) else {
        throw PlayerError("Open Emulatte once before using this launcher.")
      }
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = false
      configuration.arguments = ["--wake"]
      manager = try await workspace.openApplication(at: url, configuration: configuration)
    }
    guard let manager, manager.bundleIdentifier == id else {
      throw PlayerError("Cannot locate Emulatte.")
    }
    try Task.checkCancellation()
    let center = DistributedNotificationCenter.default()
    let (replies, reply) = AsyncStream<Reply>.makeStream()
    wakeReply = reply
    for name in [
      RuntimeManager.wakeReady, RuntimeManager.startFailed, RuntimeManager.otherAndroid,
      RuntimeManager.switchingAndroid, RuntimeManager.wakeHeard,
    ] {
      center.addObserver(
        self, selector: #selector(receivedWake(_:)), name: name, object: request.token.uuidString)
    }
    // Retry dropped notifications without delaying a successful warm launch.
    let retry = Task {
      defer { reply.finish() }
      while !Task.isCancelled {
        // A copy that finds another one open quits. Ask the one that stays.
        if self.manager?.isTerminated != false, let other = Self.openManager() { self.manager = other }
        guard let manager = self.manager, !manager.isTerminated else { return }
        if manager.isFinishedLaunching { post(RuntimeManager.requestWake, request) }
        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
      }
    }
    defer {
      retry.cancel()
      wakeReply = nil
      center.removeObserver(self)
    }
    // The stream stays open for as long as this asks. A question ignores the
    // answers that it already shows.
    var iterator = replies.makeAsyncIterator()
    var answer = await iterator.next()
    while let reply = answer, isOld(reply) { answer = await iterator.next() }
    try Task.checkCancellation()
    guard let answer else { throw PlayerError("Emulatte closed before Android was ready.") }
    return answer
  }

  private func showWaiting() {
    guard waiting == nil else { return }
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 350, height: 190),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = app.label
    let progress = NSProgressIndicator()
    progress.style = .spinning
    progress.startAnimation(nil)
    let system = NSButton(
      title: "Show Android System", target: self, action: #selector(openSystem(_:)))
    let cancel = NSButton(title: "Cancel", target: NSApp, action: #selector(NSApplication.terminate(_:)))
    cancel.keyEquivalent = "\u{1b}"
    let text = NSTextField(wrappingLabelWithString: LauncherText.waiting)
    text.alignment = .center
    text.isSelectable = false
    waitingText = text
    let stack = NSStackView(views: [progress, text, system, cancel])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.frame = window.contentView!.bounds.insetBy(dx: 16, dy: 16)
    window.contentView?.addSubview(stack)
    window.delegate = self
    window.center()
    window.makeKeyAndOrderFront(nil)
    waiting = window
  }

  var waitingMessage: String { silence.isTooLong() ? LauncherText.silent : LauncherText.waiting }

  /// Keeps asking either way. The person decides whether to go on waiting.
  private func updateWaitingText() {
    let text = waitingMessage
    if waitingText?.stringValue != text { waitingText?.stringValue = text }
  }

  private func dismissWaiting() {
    waitingText = nil
    waiting?.delegate = nil
    waiting?.close()
    waiting = nil
  }

  private func updateMute() {
    guard let sessionID,
      let muted = managerDefaults?.dictionary(forKey: RuntimeManager.speakerKey)?[sessionID.uuidString] as? Bool
    else {
      muteItem.isHidden = true
      return
    }
    muteItem.title = muted ? "Unmute Android" : "Mute Android"
    muteItem.representedObject = !muted
    muteItem.isHidden = false
  }

  @objc func setMute(_ sender: NSMenuItem) {
    guard let muted = sender.representedObject as? Bool else { return }
    post(muted ? RuntimeManager.requestMute : RuntimeManager.requestUnmute,
         RuntimeManager.WakeRequest(session: sessionID))
  }

  @objc func openSystem(_ sender: Any?) { showInLibrary(RuntimeManager.requestSystem) }
  @objc func getApps() { showInLibrary(RuntimeManager.requestGetApps) }
  @objc func settings() { showInLibrary(RuntimeManager.requestSettings) }

  private func showInLibrary(_ name: Notification.Name) {
    if let manager { NSApp.yieldActivation(to: manager) }
    post(name, RuntimeManager.WakeRequest(session: sessionID))
  }

  private func post(_ name: Notification.Name, _ request: RuntimeManager.WakeRequest) {
    DistributedNotificationCenter.default().postNotificationName(
      name, object: request.payload, userInfo: nil, deliverImmediately: true)
  }

  @objc func placeGameControls(_ sender: Any?) { controller?.placeGameControls() }
  @objc func editGameControls(_ sender: Any?) { controller?.editGameControls() }
  @objc func reopenApp(_ sender: Any?) {
    guard !terminating, let record = SessionRecord.current(), record.id == sessionID else { return }
    controller?.reopen(app, guest: record.guest)
  }
  @objc func toggleGameControls(_ sender: Any?) { controller?.toggleGameControls() }
  @objc func shake(_ sender: Any?) { controller?.shake() }
  @objc func toggleMetrics(_ sender: Any?) { controller?.toggleMetrics() }
  @objc func saveScreenshot(_ sender: Any?) { controller?.screenshot(to: .file) }
  @objc func copyScreenshot(_ sender: Any?) { controller?.screenshot(to: .pasteboard) }
  @objc func toggleRecording(_ sender: Any?) { controller?.toggleRecording() }

  private lazy var captureItems: [NSMenuItem] = {
    let commands = [
      ("Save Screenshot", #selector(saveScreenshot(_:))),
      ("Copy Screenshot", #selector(copyScreenshot(_:))),
      ("Start Recording", #selector(toggleRecording(_:))),
    ]
    return commands.map { title, action in
      let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
      item.target = self
      return item
    } + [.separator()]
  }()

  // The display source can change after the File menu is installed.
  func menuNeedsUpdate(_ menu: NSMenu) {
    if controller?.hasCaptureSource == true {
      guard captureItems.first?.menu == nil,
        let close = menu.items.firstIndex(where: { $0.action == #selector(NSWindow.performClose(_:)) })
      else { return }
      for item in captureItems.reversed() { menu.insertItem(item, at: close) }
    } else {
      for item in captureItems where item.menu === menu { menu.removeItem(item) }
    }
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(reopenApp(_:)): return !terminating && controller?.canReopen == true
    case #selector(placeGameControls(_:)): return controller?.canPlaceGameControls == true
    case #selector(editGameControls(_:)): return controller?.canEditGameControls == true
    case #selector(toggleGameControls(_:)):
      item.state = controller?.usesGameControls == true ? .on : .off
      return controller?.canToggleGameControls == true
    case #selector(shake(_:)): return controller?.canShake == true
    case #selector(toggleMetrics(_:)):
      item.state = controller?.showsMetrics == true ? .on : .off
      return controller != nil
    case #selector(saveScreenshot(_:)), #selector(copyScreenshot(_:)):
      return controller?.canCapture == true
    case #selector(toggleRecording(_:)):
      let isRecording = controller?.isRecording == true
      item.title = isRecording ? "Stop Recording" : "Start Recording"
      return isRecording || controller?.canStartRecording == true
    default: return true
    }
  }

  @objc func receivedWake(_ note: Notification) {
    func id(_ key: String) -> UUID? {
      (note.userInfo?[key] as? String).flatMap(UUID.init(uuidString:))
    }
    // Any answer shows that the manager is there.
    silence.heard()
    switch note.name {
    case RuntimeManager.wakeHeard: return
    case RuntimeManager.wakeReady: wakeReply?.yield(.ready)
    case RuntimeManager.otherAndroid:
      if let running = id("instance"), let boot = id("boot") {
        wakeReply?.yield(.otherAndroid(running: running, boot: boot))
      } else {
        wakeReply?.yield(.otherConnection)
      }
    case RuntimeManager.switchingAndroid:
      guard let target = id("instance") else { return }
      wakeReply?.yield(.switching(to: target))
    default: wakeReply?.yield(.failed)
    }
  }
  @objc private func managerExited(_ note: Notification) {
    guard let manager,
      let exited = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
      manager == exited
    else { return }
    // Still waiting for a session, which the copy that stays open can give.
    if wakeReply != nil, sessionID == nil, let other = Self.openManager() {
      self.manager = other
      return
    }
    quit()
  }
  /// For the notifications above, which macOS delivers on the main queue. AppKit
  /// answers `terminateLater` with a loop inside the call, so the queue would
  /// stop and the close it waits for could never finish. Close first instead,
  /// and let `finished` terminate.
  private func quit() {
    quitting = true
    if let controller { controller.close() } else { NSApp.terminate(nil) }
  }
  @objc private func willPause(_ note: Notification) { controller?.setPaused(true) }
  @objc private func pauseCancelled(_ note: Notification) { controller?.setPaused(false) }
  @objc private func ended(_ note: Notification) { quit() }
  func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    if let controller {
      guard !terminating, !quitting, let sessionID, SessionRecord.current()?.id == sessionID else {
        quit()
        return false
      }
      if controller.isClosing {
        reopenAfterClose = true
      } else {
        post(RuntimeManager.requestWake, RuntimeManager.WakeRequest(session: sessionID))
        controller.show()
      }
    } else {
      waiting?.makeKeyAndOrderFront(nil)
    }
    return true
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !terminating else { return .terminateLater }
    pending?.cancel()
    guard let controller else { return .terminateNow }
    if !controller.confirmQuit() { return .terminateCancel }
    terminating = true
    controller.close()
    return .terminateLater
  }

  private func finished() {
    controller = nil
    closeLink()
    if terminating {
      terminating = false
      NSApp.reply(toApplicationShouldTerminate: true)
    } else if reopenAfterClose && !quitting {
      reopenAfterClose = false
      beginLaunch()
    } else {
      NSApp.terminate(nil)
    }
  }
}
