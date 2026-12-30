import AppKit
import AppLaunchers
import Carbon
import Combine
import Lifecycle
import PlayerCore
import PlayerInput
import SwiftUI

@main
enum Emulatte {
  @MainActor static func main() {
    let args = Array(CommandLine.arguments.dropFirst())
    if let first = args.first, ["--inspect", "--probe", "--diagnostics"].contains(first) {
      let signatures = SystemSignatures()
      let caller = CommandLineCaller(
        signingIdentifier: signatures.signingIdentifier(),
        bundleIdentifier: Bundle.main.bundleIdentifier,
        bundleExtension: Bundle.main.bundleURL.pathExtension,
        isLauncher: Bundle.main.infoDictionary?["PlayerPackage"] != nil,
        isDevelopmentBuild: signatures.isDevelopmentBuild)
      // Before anything reads a file or a socket for the caller.
      if let refusal = caller.refusal(of: first) {
        FileHandle.standardError.write(Data((refusal + "\n").utf8))
        exit(DeveloperFlag.refusedStatus)
      }
      // `--probe` is told which engine to ask.
      if first == "--diagnostics" { EngineTrust.install(launcher: nil) }
      Task {
        do {
          try await Diagnostics.run(args)
          exit(EXIT_SUCCESS)
        } catch {
          FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
          exit(EXIT_FAILURE)
        }
      }
      dispatchMain()
    }

    let app = NSApplication.shared
    RecoveredSettings.onNotice { message, file in
      Task { @MainActor in
        let alert = NSAlert()
        alert.messageText = "Emulatte couldn’t read saved settings"
        alert.informativeText = message
        alert.addActions(primary: "Show in Finder", cancel: "Close")
        if alert.runModal() == .alertFirstButtonReturn {
          NSWorkspace.shared.activateFileViewerSelecting([file])
        }
      }
    }
    let delegate: any NSApplicationDelegate
    let metadata = Bundle.main.infoDictionary ?? [:]
    if let name = metadata["PlayerPackage"] as? String,
      let activity = metadata["PlayerActivity"] as? String,
      // The name macOS shows, which may say that this is the Android app.
      let label = metadata["CFBundleName"] as? String
    {
      guard let owner = (metadata[AppLauncher.instanceKey] as? String).flatMap(LauncherOwner.init)
      else { exit(EXIT_FAILURE) }
      EngineTrust.install(launcher: metadata)
      delegate = LauncherDelegate(
        app: GuestApp(package: name, activity: activity, label: label), owner: owner)
    } else {
      EngineTrust.install(launcher: nil)
      // Before anything opens a shared folder or starts the engine, which inherits the limit.
      OpenFileLimit.raise()
      // Before the library exists, because that reads settings and listens for launchers.
      switch LauncherLock.claim() {
      case .mine(let lock): delegate = LibraryDelegate(lock: lock)
      case .unavailable: delegate = LibraryDelegate(lock: nil)
      case .taken: delegate = SecondCopyDelegate()
      }
    }
    app.setActivationPolicy(delegate is LauncherDelegate ? .regular : .accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}

@MainActor
final class LibraryDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
  let model: LibraryModel
  private var library: NSWindow?
  private var libraryIsOpen = false
  var removingData = false
  let removalNotice = DeferredNotice()
  /// Ends what the removal waits for.
  var removalControl: DelayedProgress.Control?
  /// Counts how often the library has closed. It is the same window every time.
  private(set) var libraryClosings = 0
  var removalLock: SessionLock?
  private static let systemQuitLimit = Duration.seconds(60)
  /// Leftover launchers take moments to move. A disk that hangs must not keep the app open.
  private static let cleanupLimit = Duration.seconds(5)
  /// The clean-up is done and nothing is left to ask.
  private var isReadyToQuit = false
  /// A later Quit must not replace the reply owed to macOS.
  private var pendingReply: ((Bool) -> Void)?
  private var status: MenuBar?
  private var muteWatch: AnyCancellable?

  func muteCommand() -> NSMenuItem {
    let item = NSMenuItem(title: "", action: #selector(toggleMute), keyEquivalent: "")
    item.target = self
    muteWatch = model.session.$output.sink { [weak item] output in
      item?.isHidden = output == nil
      item?.title = output?.wanted.muted == true ? "Unmute Android" : "Mute Android"
    }
    return item
  }
  private var confirmedDownload: Int?

  init(lock: LauncherLock?) { model = LibraryModel(lock: lock) }

  func applicationDidFinishLaunching(_ notification: Notification) {
    model.bringForward = { [weak self] in self?.showLibrary() }
    model.session.onGetApps = { [weak self] in self?.getApps() }
    model.activationChanged = { [weak self] in self?.updateActivation() }
    model.session.hasLibraryWindow = { [weak self] in self?.library?.isVisible == true }
    installMenus(name: "Emulatte", library: self)
    status = MenuBar(library: self)
    // Before anything here can start Android, while the session lock is not ours.
    model.notifications.removeLeftoversAtLaunch(
      holdsLauncherLock: model.launcherLock != nil, managedElsewhere: SessionLock.isTaken)
    let session = model.session
    // Finder can deliver files before the library has a bringForward callback.
    let openedFiles = !model.packages.isEmpty
    // A Dock launch waits for the helper's scoped request. Starting here too
    // could repeat a failed boot before the helper has registered.
    if CommandLine.arguments.contains("--wake") {
      if openedFiles || !session.settings.isConfigured { showLibrary() }
      return
    }
    if openedFiles || !BackgroundLogin.launchedAtLogin { showLibrary() }
    session.background.handle(.prepare, session: session)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  /// Only a regular app has a menu bar, a Dock icon and a place in Cmd-Tab.
  /// An installation may need attention after both windows close.
  private func updateActivation() {
    let isRegular = AndroidLifecycle.needsDockIcon(
      libraryOpen: libraryIsOpen, systemOpen: model.session.hasSystemWindow?() == true,
      installing: model.session.installing?())
    let policy = isRegular ? NSApplication.ActivationPolicy.regular : .accessory
    if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
  }

  func windowWillClose(_ notification: Notification) {
    libraryIsOpen = false
    libraryClosings += 1
    removalControl?.end(.closed)
    removalNotice.drop()
    updateActivation()
    // The window still counts as visible until this returns.
    Task { model.session.pauseIfIdle() }
  }

  func windowDidMiniaturize(_ notification: Notification) { model.session.pauseIfIdle() }
  func windowDidDeminiaturize(_ notification: Notification) { model.session.pauseIfIdle() }
  func applicationDidHide(_ notification: Notification) { model.session.pauseIfIdle() }
  func applicationDidUnhide(_ notification: Notification) { model.session.pauseIfIdle() }

  func application(_ application: NSApplication, open urls: [URL]) {
    model.inspect(urls)
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    showLibrary()
    return true
  }

  @objc func showLibrary() {
    libraryIsOpen = true
    updateActivation()
    if library == nil {
      let root = LibraryView(model: model, session: model.session)
      let window = NSWindow(contentViewController: NSHostingController(rootView: root))
      window.setContentSize(NSSize(width: 930, height: 620))
      window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
      window.toolbarStyle = .unified
      window.collectionBehavior = [.fullScreenPrimary]
      window.title = "Emulatte"
      window.tabbingMode = .disallowed
      window.isReleasedWhenClosed = false
      window.center()
      window.setFrameAutosaveName("Emulatte.Library")
      window.delegate = self
      library = window
      model.libraryWindow = window
    }
    library?.makeKeyAndOrderFront(nil)
    NSApp.activate()
    model.session.pauseIfIdle()
  }

  @objc func openPackages() {
    showLibrary()
    model.choosePackages()
  }
  @objc func sendFiles() {
    model.page = .sharing
    showLibrary()
    model.transfers.choose(model: model)
  }
  @objc func receiveFile() {
    model.page = .sharing
    showLibrary()
    model.transfers.receive(model: model)
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    let session = model.session
    switch item.action {
    case #selector(removeAllData): return !removingData && library?.attachedSheet == nil
    case #selector(openSelectedApp): return canOpenApp
    case #selector(getInfo), #selector(showAppSettings), #selector(forceStopApp):
      return canManageApp
    case #selector(uninstallApp): return canUninstallApp
    case #selector(findApps):
      return NSApp.keyWindow === library && session.ready && !session.library.isEmpty
    case #selector(start):
      item.title = session.settings.isConfigured
        ? (session.settings.mode == .managed ? "Start Android" : "Connect") : "Set Up Android…"
      return session.canChangeInstance
    case #selector(renameInstance), #selector(removeInstance): return session.canManageInstance
    case #selector(systemWindow): return session.hasControl
    case #selector(forceStop): return session.phase == .stopping && session.ownsEngine
    case #selector(stop):
      item.title = session.settings.mode == .managed ? "Stop Android" : "Disconnect"
      return session.phase != .stopped && session.phase != .stopping
    case #selector(togglePause):
      item.title = session.phase == .paused ? "Resume Android" : "Pause Android"
      return session.ready || session.phase == .paused
    case #selector(openAndroidSettings(_:)):
      return session.ready && model.appManagement.supported
    case #selector(toggleReady):
      item.state = session.background.keepReady ? .on : .off
      return model.canChangeKeepReady
    case #selector(toggleLogin):
      item.state = BackgroundLogin.enabled ? .on : .off
      return !model.changingLogin
    case #selector(sendFiles), #selector(receiveFile):
      return session.ready && !model.transfers.busy
    default: return true
    }
  }
  @objc func findApps() {
    model.page = .apps
    model.focusSearch = true
  }

  @objc func settings() { model.configure() }
  @objc func toggleReady() { model.setKeepReady(!model.session.background.keepReady) }
  @objc func toggleLogin() { model.setLogin(!BackgroundLogin.enabled) }
  @objc func toggleMute() { model.session.toggleMute() }
  @objc func togglePause() { model.session.togglePauseByHand() }
  @objc func start() { model.start() }
  @objc func renameInstance() {
    model.configure()
    model.renameInstance()
  }
  @objc func removeInstance() {
    model.configure()
    model.removeInstance()
  }
  @objc func systemWindow() {
    model.openSystem()
    NSApp.activate()
  }
  @objc func stop() { model.session.requestStop() }
  @objc func forceStop() { model.session.forceStop() }

  /// Log out, restart and shut down send a quit event that carries a reason.
  private var isSystemQuit: Bool {
    let reason = AEKeyword(0x7768_793F)  // 'why?', which AERegistry.h calls kAEQuitReason
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      event.eventID == AEEventID(kAEQuitApplication)
    else { return false }
    return event.attributeDescriptor(forKeyword: reason) != nil
      || event.paramDescriptor(forKeyword: reason) != nil
  }

  /// Cancelling would also call off the restart, so ask macOS to wait. AppKit
  /// then runs a modal loop that hides the status menu, so there is a limit.
  func waitForAndroid(
    _ sender: NSApplication, reply: @escaping (Bool) -> Void
  ) -> NSApplication.TerminateReply {
    let session = model.session
    pendingReply = reply
    let deadline = Task {
      do { try await Task.sleep(for: Self.systemQuitLimit) } catch { return }
      guard !Task.isCancelled, session.onTermination != nil else { return }
      session.onTermination = nil
      pendingReply.take()?(false)
      model.error = LibraryFailure(
        "Emulatte cancelled the restart or logout", "Android is still stopping.",
        recovery: .page(.runtime))
      showLibrary()
    }
    session.onTermination = { [self] allowed in
      deadline.cancel()
      if allowed { finishQuit(sender) } else { pendingReply.take()?(false) }
    }
    // A stop that is already under way only needs time.
    if session.phase != .stopping { Task { session.stopToQuit() } }
    return .terminateLater
  }

  private var hasInstanceWork: Bool {
    model.session.instanceTasks.busy || QuitTasks.engineCommands.busy
  }

  /// Every quit that goes ahead ends here, once Android has stopped. Until it is
  /// over, nothing may start Android again.
  private func finishQuit(_ sender: NSApplication) {
    let session = model.session
    guard !session.quitPending else { return }
    session.quitPending = true
    Task {
      await model.retryLauncherCleanup(within: Self.cleanupLimit)
      let deadline = ContinuousClock.now + Self.systemQuitLimit
      async let instances: Void = session.instanceTasks.waitForQuit(within: Self.systemQuitLimit)
      await model.fileTasks.waitForQuit(within: Self.systemQuitLimit)
      await instances
      // Even the last task can launch a command. Wait for its exit using
      // only the time left from the same quit deadline.
      let remaining = ContinuousClock.now.duration(to: deadline)
      if remaining > .zero { await QuitTasks.engineCommands.waitForQuit(within: remaining) }
      confirmedDownload = nil
      // A cancelled share may have just recovered a file. Let the person see
      // its location and dismiss the warning before accepting another quit.
      let instance = hasInstanceWork
      guard !instance, !model.fileTasks.busy, !model.hasSharedSaveWarning else {
        session.quitPending = false
        pendingReply.take()?(false)
        if !model.hasSharedSaveWarning, model.error == nil {
          model.error = LibraryFailure(
            instance
              ? "Emulatte is still working on an Android instance"
              : "Emulatte is still finishing a file operation",
            "Wait for it to finish, then quit again.",
            recovery: .page(instance ? .runtime : .sharing))
        }
        model.bringForward?()
        return
      }
      if let reply = pendingReply.take() { return reply(true) }
      isReadyToQuit = true
      sender.terminate(nil)
      // Only reached if something called the quit off.
      isReadyToQuit = false
      session.quitPending = false
    }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    requestQuit(sender) { download in
      let session = model.session
      guard AndroidLifecycle.needsQuitConfirmation(
        phase: session.phase, installingImage: session.imageSetup?.installing == true,
        download: download, confirmedDownload: confirmedDownload
      ) else { return true }
      return session.confirm(.quit)
    }
  }

  func requestQuit(_ sender: NSApplication, confirm: (Int?) -> Bool) -> NSApplication.TerminateReply {
    let session = model.session
    // Read the event before any alert, which handles events of its own.
    let isSystemQuit = isSystemQuit
    if session.removingAllData { return .terminateCancel }
    if isReadyToQuit, session.phase == .stopped { return .terminateNow }
    let reply = { (allowed: Bool) in sender.reply(toApplicationShouldTerminate: allowed) }
    func pendingQuit() -> NSApplication.TerminateReply? {
      guard pendingReply != nil || session.quitPending else { return nil }
      // A logout can join a normal quit. A second request cannot take
      // the first one's place or start a second deadline.
      guard isSystemQuit else { return .terminateCancel }
      if pendingReply == nil { pendingReply = reply }
      return .terminateLater
    }
    if let pending = pendingQuit() { return pending }
    let download = GetApps.shared.downloadID
    // Skip the dialog for an existing warning. The modal loop can also deliver
    // a new one and finish stopping Android before the person answers.
    if !model.hasSharedSaveWarning, !confirm(download) { return .terminateCancel }
    if let pending = pendingQuit() { return pending }
    if model.hasSharedSaveWarning {
      model.bringForward?()
      return .terminateCancel
    }
    if session.removingInstance {
      pendingReply = reply
      model.ownershipScan.abandon()
      session.onTermination = { [self] allowed in
        if allowed { finishQuit(sender) } else { pendingReply.take()?(false) }
      }
      return .terminateLater
    }
    if session.phase == .stopped {
      session.dropSwitch()
      guard hasInstanceWork || model.fileTasks.busy || model.mayHaveLauncherCleanup
      else { return .terminateNow }
      // A normal quit is asked for again afterwards. It can come from inside a
      // task, and waiting in here would then hold up the main queue.
      if isSystemQuit { pendingReply = reply }
      finishQuit(sender)
      return isSystemQuit ? .terminateLater : .terminateCancel
    }
    if isSystemQuit {
      confirmedDownload = nil
      return waitForAndroid(sender, reply: reply)
    }
    // Keep the regular event loop running. If a shutdown stalls the user
    // can still reach the status menu and the explicit force-stop warning.
    confirmedDownload = download
    session.onTermination = { [weak self] allowed in
      if allowed { self?.finishQuit(sender) } else { self?.confirmedDownload = nil }
    }
    Task {
      if session.phase == .stopping { session.forceStop() } else { session.stopToQuit() }
    }
    return .terminateCancel
  }
}

@MainActor
func installMenus(name: String, library: LibraryDelegate? = nil) {
  let bar = NSMenu()
  func addMenu(_ title: String) -> NSMenu {
    let menu = NSMenu(title: title)
    let item = NSMenuItem()
    item.submenu = menu
    bar.addItem(item)
    return menu
  }
  let app = addMenu(name)
  app.addItem(
    withTitle: "About \(name)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
    keyEquivalent: "")
  app.addItem(.separator())
  app.addItem(
    withTitle: "Settings…", action: #selector(LibraryDelegate.settings), keyEquivalent: ","
  ).target = NSApp.delegate
  if let library {
    app.addItem(
      withTitle: "Remove All Emulatte Data…", action: #selector(LibraryDelegate.removeAllData),
      keyEquivalent: "").target = library
  }
  app.addItem(.separator())
  let services = NSMenu(title: "Services")
  app.addItem(withTitle: services.title, action: nil, keyEquivalent: "").submenu = services
  NSApp.servicesMenu = services
  app.addItem(.separator())
  app.addItem(
    withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
  app.addItem(
    withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)),
    keyEquivalent: "h"
  )
  .keyEquivalentModifierMask = [.command, .option]
  app.addItem(
    withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)),
    keyEquivalent: "")
  app.addItem(.separator())
  app.addItem(
    withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
  let file = addMenu("File")
  if let library {
    file.addItem(
      withTitle: "Open Package…", action: #selector(LibraryDelegate.openPackages),
      keyEquivalent: "o"
    ).target = library
    file.addItem(
      withTitle: "Send Files to Android…", action: #selector(LibraryDelegate.sendFiles),
      keyEquivalent: ""
    ).target = library
    file.addItem(
      withTitle: "Receive a File from Android…", action: #selector(LibraryDelegate.receiveFile),
      keyEquivalent: ""
    ).target = library
    file.addItem(.separator())
    library.addAppCommands(to: file)
    file.addItem(.separator())
  } else {
    file.addItem(
      withTitle: "Reopen App", action: #selector(LauncherDelegate.reopenApp(_:)), keyEquivalent: ""
    ).target = NSApp.delegate
    file.addItem(.separator())
    file.delegate = NSApp.delegate as? LauncherDelegate
    file.addItem(
      withTitle: "Save", action: #selector(ControlsEditorWindow.saveDocument(_:)), keyEquivalent: "s")
  }
  file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
  let edit = addMenu("Edit")
  edit.addItem(
    withTitle: "Undo", action: #selector(ControlsProfileWindow.undoProfile(_:)), keyEquivalent: "z")
  edit.addItem(
    withTitle: "Redo", action: #selector(ControlsProfileWindow.redoProfile(_:)), keyEquivalent: "z"
  ).keyEquivalentModifierMask = [.command, .shift]
  edit.addItem(.separator())
  for (title, action, key) in [
    ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
    ("Select All", "selectAll:", "a"),
  ] {
    edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
  }
  if library == nil {
    edit.addItem(
      withTitle: "Delete", action: #selector(ControlsEditorWindow.delete(_:)), keyEquivalent: "\u{8}")
  }
  if let library {
    edit.addItem(.separator())
    edit.addItem(
      withTitle: "Find…", action: #selector(LibraryDelegate.findApps), keyEquivalent: "f"
    ).target = library
  }
  edit.addItem(.separator())
  edit.addItem(
    withTitle: "Copy Mac Text to Android Clipboard",
    action: #selector(InputView.copyTextToAndroid(_:)), keyEquivalent: "")
  edit.addItem(
    withTitle: "Copy Android Text to Mac Clipboard", action: #selector(InputView.copyTextToMac(_:)),
    keyEquivalent: "")
  let view = addMenu("View")
  view.addItem(
    withTitle: "Actual Size", action: #selector(WindowHost.actualSize(_:)), keyEquivalent: "")
  view.addItem(
    withTitle: "Fit to Screen", action: #selector(WindowHost.fitToScreen(_:)), keyEquivalent: "")
  if library == nil {
    view.addItem(WindowHost.sizeMenu)
    view.addItem(WindowHost.interfaceMenu)
    view.addItem(
      withTitle: "Show Frame Rates", action: #selector(LauncherDelegate.toggleMetrics(_:)),
      keyEquivalent: ""
    ).target = NSApp.delegate
  }
  view.addItem(.separator())
  view.addItem(
    withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)),
    keyEquivalent: "f"
  )
  .keyEquivalentModifierMask = [.command, .control]
  if library == nil {
    let game = addMenu("Game")
    game.addItem(
      withTitle: "Edit Game Controls…", action: #selector(LauncherDelegate.editGameControls(_:)),
      keyEquivalent: ""
    )
    .target = NSApp.delegate
    game.addItem(
      withTitle: "Place Game Controls…", action: #selector(LauncherDelegate.placeGameControls(_:)),
      keyEquivalent: ""
    ).target = NSApp.delegate
    (NSApp.delegate as? LauncherDelegate)?.alignmentMenu.install(in: game)
    let mapping = game.addItem(
      withTitle: "Enable Game Controls", action: #selector(LauncherDelegate.toggleGameControls(_:)),
      keyEquivalent: "")
    mapping.target = NSApp.delegate
    // No key equivalent: the controls take the key before the menu sees it.
    mapping.toolTip = "The key above Tab also switches the game controls off and on."
    let shake = game.addItem(
      withTitle: "Shake", action: #selector(LauncherDelegate.shake(_:)), keyEquivalent: "")
    shake.target = NSApp.delegate
    shake.toolTip = "Shakes the phone once, as far as Android's motion sensors can tell."
  }
  let android = addMenu("Android")
  android.addItem(withTitle: "Back", action: #selector(InputView.androidBack(_:)), keyEquivalent: "[")
  if let library {
    android.addItem(.separator())
    func command(_ title: String, _ action: Selector) {
      android.addItem(withTitle: title, action: action, keyEquivalent: "").target = library
    }
    command("Start Android", #selector(LibraryDelegate.start))
    command("Pause Android", #selector(LibraryDelegate.togglePause))
    android.addItem(library.muteCommand())
    command("Stop Android", #selector(LibraryDelegate.stop))
    command("Force Stop Android…", #selector(LibraryDelegate.forceStop))
    android.addItem(.separator())
    command("Rename Instance…", #selector(LibraryDelegate.renameInstance))
    command("Remove Instance…", #selector(LibraryDelegate.removeInstance))
    android.addItem(.separator())
    command("Show Android System", #selector(LibraryDelegate.systemWindow))
    android.addItem(library.androidSettingsMenu())
    android.addItem(.separator())
    command("Keep Android Ready", #selector(LibraryDelegate.toggleReady))
    command("Open at Login", #selector(LibraryDelegate.toggleLogin))
  }
  let window = addMenu("Window")
  window.addItem(
    withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
  window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
  if let library {
    window.addItem(.separator())
    window.addItem(
      withTitle: "Application Library", action: #selector(LibraryDelegate.showLibrary),
      keyEquivalent: "1"
    ).target = library
  } else {
    window.addItem(
      withTitle: "Rotate", action: #selector(WindowHost.rotateWindow(_:)), keyEquivalent: "")
    window.addItem(
      withTitle: "Lock Aspect Ratio", action: #selector(WindowHost.toggleAspectLock(_:)),
      keyEquivalent: "")
    window.addItem(
      withTitle: "Always on Top", action: #selector(WindowHost.toggleAlwaysOnTop(_:)),
      keyEquivalent: "")
    window.addItem(.separator())
    if let launcher = NSApp.delegate as? LauncherDelegate { window.addItem(launcher.muteItem) }
    window.addItem(
      withTitle: "Show Android System", action: #selector(LauncherDelegate.openSystem(_:)),
      keyEquivalent: ""
    )
    .target = NSApp.delegate
  }
  window.addItem(.separator())
  window.addItem(
    withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)),
    keyEquivalent: "")
  let help = addMenu("Help")
  help.addItem(
    withTitle: "Get Apps", action: #selector(LibraryDelegate.getApps), keyEquivalent: ""
  ).target = NSApp.delegate
  if let library {
    help.addItem(
      withTitle: RuntimeLabels.diagnostics, action: #selector(LibraryDelegate.collectDiagnostics),
      keyEquivalent: ""
    ).target = library
  }
  NSApp.mainMenu = bar
  NSApp.helpMenu = help
  NSApp.windowsMenu = window
}
