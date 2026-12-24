import AppKit
import PlayerCore
import PlayerInput
import SwiftUI

@main
enum Emulatte {
  @MainActor static func main() {
    let args = Array(CommandLine.arguments.dropFirst())
    if let first = args.first, ["--inspect", "--probe", "--diagnostics"].contains(first) {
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
    let delegate: any NSApplicationDelegate
    let metadata = Bundle.main.infoDictionary ?? [:]
    if let name = metadata["PlayerPackage"] as? String,
      let activity = metadata["PlayerActivity"] as? String,
      let label = metadata["PlayerLabel"] as? String
    {
      delegate = LauncherDelegate(app: GuestApp(package: name, activity: activity, label: label))
    } else {
      delegate = LibraryDelegate()
    }
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}

@MainActor
final class LibraryDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
  let model = LibraryModel()
  private var library: NSWindow?
  private var status: NSStatusItem?

  func applicationDidFinishLaunching(_ notification: Notification) {
    model.bringForward = { [weak self] in self?.showLibrary() }
    installMenus(name: "Emulatte", library: self)
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(
      systemSymbolName: "square.stack.3d.up", accessibilityDescription: "Emulatte")
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    status = item
    // A Dock launch waits for the helper's scoped request. Starting here too
    // could repeat a failed boot before the helper has registered.
    if !CommandLine.arguments.contains("--wake") || !model.session.settings.isConfigured {
      showLibrary()
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    model.inspect(urls)
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    showLibrary()
    return true
  }

  @objc func showLibrary() {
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
      library = window
    }
    library?.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }

  @objc func openPackages() { model.choosePackages() }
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
    if item.action == #selector(sendFiles) || item.action == #selector(receiveFile) {
      return model.session.ready && !model.transfers.busy
    }
    return true
  }
  @objc func settings() { model.configure() }
  @objc func start() { model.start() }
  @objc func pauseOrResume() { model.session.togglePause() }
  @objc func systemWindow() { model.openSystem() }
  @objc func stop() { model.session.requestStop() }
  @objc func forceStop() { model.session.forceStop() }

  func menuNeedsUpdate(_ menu: NSMenu) {
    let session = model.session
    menu.removeAllItems()
    menu.addItem(withTitle: "Android · \(session.phase.label)", action: nil, keyEquivalent: "")
    menu.addItem(.separator())
    func add(_ title: String, _ selector: Selector) {
      menu.addItem(withTitle: title, action: selector, keyEquivalent: "").target = self
    }
    add("Show Applications", #selector(showLibrary))
    add("Open Package…", #selector(openPackages))
    if session.phase == .stopped {
      add(session.settings.isConfigured ? "Start Android" : "Set Up Android…", #selector(start))
    }
    if session.hasControl { add("Show Android System", #selector(systemWindow)) }
    if session.phase == .running || session.phase == .paused {
      add(session.phase == .paused ? "Resume Android" : "Pause Android", #selector(pauseOrResume))
    }
    if session.phase != .stopped, session.phase != .stopping {
      add(session.ownsEngine ? "Stop Android" : "Disconnect", #selector(stop))
    } else if session.phase == .stopping, session.ownsEngine {
      add("Force Stop Android…", #selector(forceStop))
    }
    menu.addItem(.separator())
    menu.addItem(
      withTitle: "Quit Emulatte", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
    )
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let session = model.session
    guard session.phase != .stopped else { return .terminateNow }
    // Keep the regular event loop running. If a shutdown stalls the user
    // can still reach the status menu and the explicit force-stop warning.
    session.onTermination = { allowed in
      if allowed { Task { @MainActor in sender.terminate(nil) } }
    }
    Task {
      if session.phase == .stopping { session.forceStop() } else { session.requestStop() }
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
  if let library {
    app.addItem(.separator())
    app.addItem(
      withTitle: "Settings…", action: #selector(LibraryDelegate.settings), keyEquivalent: ","
    ).target = library
  }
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
  }
  file.addItem(withTitle: "Back", action: #selector(InputView.androidBack(_:)), keyEquivalent: "[")
  if library == nil {
    file.addItem(
      withTitle: "Reopen App", action: #selector(LauncherDelegate.reopenApp(_:)), keyEquivalent: ""
    ).target = NSApp.delegate
  }
  file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
  let edit = addMenu("Edit")
  for (title, action, key) in [
    ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
    ("Select All", "selectAll:", "a"),
  ] {
    edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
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
  if library == nil { view.addItem(WindowHost.interfaceMenu) }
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
      withTitle: "Enable Game Controls", action: #selector(LauncherDelegate.toggleGameControls(_:)),
      keyEquivalent: ""
    )
    .target = NSApp.delegate
    game.addItem(.separator())
    game.addItem(
      withTitle: "Show Frame Rate", action: #selector(LauncherDelegate.toggleMetrics(_:)),
      keyEquivalent: ""
    )
    .target = NSApp.delegate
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
      withTitle: "Lock Aspect Ratio", action: #selector(WindowHost.toggleAspectLock(_:)),
      keyEquivalent: "")
    window.addItem(.separator())
    window.addItem(
      withTitle: "Show Android System", action: #selector(LauncherDelegate.openSystem(_:)),
      keyEquivalent: ""
    )
    .target = NSApp.delegate
  }
  if let library {
    let help = addMenu("Help")
    help.addItem(
      withTitle: "Collect Diagnostics…", action: #selector(LibraryDelegate.collectDiagnostics),
      keyEquivalent: ""
    ).target = library
    NSApp.helpMenu = help
  }
  NSApp.mainMenu = bar
  NSApp.windowsMenu = window
}
