import AppKit
import Combine
import EngineClient
import Lifecycle
import PlayerCore

@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
  private unowned let library: LibraryDelegate
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private let memory = BackgroundMemory()
  private var levelWatch: AnyCancellable?
  private var phaseWatch: AnyCancellable?
  private var session: RuntimeManager { library.model.session }

  init(library: LibraryDelegate) {
    self.library = library
    super.init()
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.delegate = self
    item.menu = menu
    phaseWatch = session.$phase.sink { [weak self] phase in self?.updateIcon(phase) }
  }

  private func updateIcon(_ phase: AndroidLifecycle.Phase) {
    let symbol = switch phase {
    case .stopped: "square.stack.3d.up"
    case .starting, .waitingForAndroid, .stopping: "hourglass"
    case .running: "square.stack.3d.up.fill"
    case .paused: "pause.circle"
    }
    let title = "Emulatte · Android \(phase.label)"
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
    image?.isTemplate = true
    item.button?.image = image
    item.button?.toolTip = title
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    func note(_ title: String) {
      menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
    }
    @discardableResult
    func add(_ title: String, _ selector: Selector, target: AnyObject? = nil) -> NSMenuItem {
      let entry = menu.addItem(withTitle: title, action: selector, keyEquivalent: "")
      entry.target = target ?? library
      return entry
    }

    let state = session.backgroundState()
    note("Android · \(state.phase.label)")
    levelWatch = nil
    if let output = session.output {
      let mute = add(output.acknowledged.muted ? "Unmute Android" : "Mute Android",
                     #selector(LibraryDelegate.toggleMute))
      let slider = NSSlider(value: output.selected.gain, minValue: 0, maxValue: 1,
                            target: self, action: #selector(volume(_:)))
      slider.setAccessibilityLabel("Volume")
      let row = NSStackView(views: [NSTextField(labelWithString: "Volume"), slider])
      row.edgeInsets = NSEdgeInsets(top: 4, left: 20, bottom: 4, right: 16)
      row.frame.size = NSSize(width: 240, height: 30)
      row.autoresizingMask = [.width]
      let item = NSMenuItem()
      item.view = row
      menu.addItem(item)
      levelWatch = session.$output.sink { [weak slider, weak mute] output in
        slider?.isEnabled = output != nil
        mute?.isEnabled = output != nil
        guard let output else { return }
        mute?.title = output.acknowledged.muted ? "Unmute Android" : "Mute Android"
        slider?.doubleValue = output.selected.gain
        slider?.setAccessibilityValueDescription(output.selected.gain.formatted(.percent.precision(.fractionLength(0))))
      }
      menu.addItem(.separator())
    }
    add("Open Library", #selector(LibraryDelegate.showLibrary))
    add("Open Package…", #selector(LibraryDelegate.openPackages))
    if session.hasControl {
      add("Show Android System", #selector(LibraryDelegate.systemWindow))
    }
    if session.ready, library.model.appManagement.supported {
      menu.addItem(library.androidSettingsMenu())
    }
    let apps = session.runningApps.sorted {
      ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending
    }
    if !apps.isEmpty {
      menu.addItem(.separator())
      note("Open Android apps")
      for app in apps {
        let entry = add(app.localizedName ?? "Android app", #selector(focus(_:)), target: self)
        entry.representedObject = app
      }
    }

    menu.addItem(.separator())
    switch state.phase {
    case .stopped:
      let start = state.local ? "Start Android" : "Connect"
      add(state.configured ? start : "Set Up Android…", #selector(LibraryDelegate.start)).isEnabled =
        !session.updates.inUse
    case .running, .paused:
      if state.phase == .paused {
        add("Resume Android", #selector(resume), target: self)
      } else {
        add("Pause Android", #selector(pause), target: self)
      }
    case .stopping where session.ownsEngine:
      add("Force Stop Android…", #selector(LibraryDelegate.forceStop))
    default: break
    }
    if state.offerStop(underPressure: memory.underPressure) {
      note("Low memory · \(memory.footprint(session))")
      add("Stop Android to Free Memory", #selector(freeMemory), target: self)
    } else if state.phase != .stopped && state.phase != .stopping {
      add(state.local ? "Stop Android" : "Disconnect", #selector(LibraryDelegate.stop))
    }

    if session.updates.isWaiting && !session.updates.inUse {
      menu.addItem(.separator())
      note("An Android update is waiting")
      add(UpdateText.goBackCommand, #selector(goBack), target: self).isEnabled =
        !session.updates.previousTooOld
      if session.updates.previousTooOld { note("The previous Android version is too old.") }
    }

    menu.addItem(.separator())
    let keep = add("Keep Android Ready", #selector(LibraryDelegate.toggleReady))
    keep.isEnabled = state.local || state.keepReady
    keep.state = state.keepReady ? .on : .off
    if !state.local {
      note("Requires a local engine.")
    } else if state.mirrorsNotifications {
      note("Mirrored notifications keep Android running.")
    } else {
      note("Pauses 10 seconds after the last window closes.")
    }
    let login = add("Open at Login", #selector(LibraryDelegate.toggleLogin))
    login.state = BackgroundLogin.enabled ? .on : .off
    login.isEnabled = !library.model.changingLogin
    menu.addItem(.separator())
    add("Settings…", #selector(LibraryDelegate.settings))
    add("About Emulatte", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
    menu.addItem(.separator())
    add("Quit Emulatte", #selector(NSApplication.terminate(_:)), target: NSApp).keyEquivalent = "q"
  }

  @objc private func volume(_ sender: NSSlider) {
    session.changeOutput(.volume(sender.doubleValue))
  }

  @objc private func focus(_ sender: NSMenuItem) {
    guard let app = sender.representedObject as? NSRunningApplication,
      session.runningApps.contains(app)
    else { return }
    session.wakeForWindow()
    NSApp.yieldActivation(to: app)
    _ = app.activate(options: [.activateAllWindows])
  }

  @objc private func pause() {
    if session.phase == .running { session.togglePauseByHand() }
  }

  @objc private func resume() {
    if session.phase == .paused { session.togglePauseByHand() }
  }

  @objc private func goBack() { session.updates.goBack() }

  @objc private func freeMemory() {
    session.background.handle(.freeMemory(underPressure: memory.underPressure), session: session)
  }
}
