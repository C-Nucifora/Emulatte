import AccessibilityBridge
import AppKit
import CoreGraphics
import EngineClient
import FrameDisplay
import GameControls
import OSLog
import PlayerCore
import PlayerInput
import PlayerWindows

extension DisplayMode {
  fileprivate func command(_ index: Int) -> EngineCommand {
    .display(index, width: width, height: height, refreshRate: rate)
  }
}

@MainActor
final class DisplayWindow: NSObject, NSWindowDelegate {
  private let window: WindowHost
  private let drops: DropView
  private let input: InputView
  private let typing: TextInputSession
  private let frames: FrameDisplayView
  let control: EngineControl
  let route: EngineRoute
  /// In a launcher whose manager starts the app and hands over drops.
  private let link: ManagerLink?
  private let index: Int
  private let runtime: URL
  private let managed: Bool
  private let refreshRate: Int?
  private var lease: DisplayLease?
  private var watching = false
  private var visible = false
  private var launchTask: Task<Void, Never>?
  private var displayTask: Task<Void, Never>?
  private var densityTask: Task<Void, Never>?
  private var displayGuest: GuestClient?
  private var currentDisplay: GuestDisplayState? {
    didSet { window.reportedDPI = currentDisplay?.density }
  }
  private var pendingResizes = 0
  private var densityChange = DisplayDensity()
  private var clipboardTask: Task<Void, Never>?
  /// Game controls: the profile, its session and the editor. See WindowControls.swift.
  private let controls: WindowControls
  /// Surface frames: asks an engine that offers them. See WindowSurfaces.swift.
  private let surfaces: WindowSurfaces
  /// Accessibility: mirrors this window's Android display for VoiceOver and
  /// Switch Control. It connects only while one of them is on.
  private var session: UUID?
  private var accessibilityWatch: AccessibilityWatch?
  /// Screenshots and recordings. See WindowCaptures.swift.
  private let captures: WindowCaptures
  /// The line under the title: a recording that runs, and the frame rate.
  private let status: WindowStatus
  var usesGameControls: Bool { controls.isOn }
  var canEditGameControls: Bool {
    launched && !closing && !paused && input.sourceSize != .zero
  }
  var canPlaceGameControls: Bool { controls.canPlace }
  var canToggleGameControls: Bool {
    canEditGameControls && controls.mode == .play && controls.hasControls
  }
  var canShake: Bool { canEditGameControls && controls.canShake }
  var showsMetrics: Bool { status.showsRates }
  var hasCaptureSource: Bool { frames.captureSource != nil }
  var canCapture: Bool {
    !closing && hasFrame && input.sourceSize != .zero && frames.captureSource != nil
  }
  var canStartRecording: Bool { !paused && canCapture }
  var isRecording: Bool { captures.isRecording }
  private var needsKeyboardFocus = false
  private var waitingForPort = false
  private var waitingForUnlock = false
  /// Android has no display for this window, also after `PanelChanges.repair`.
  private var displayMissing = false
  private var requestedDisplay = false
  private var closing = false
  var isClosing: Bool { closing }
  private var showingError = false
  private let message = NSTextField(labelWithString: "Waiting for the first frame…")
  var onClose: (() -> Void)?
  var onVisibilityChange: ((InstallWait.Window) -> Void)?
  var onUnlockNeeded: (() -> Void)?
  var canReopen: Bool {
    lease != nil && launched && !closing && !paused && !showingError
      && launchTask == nil && window.attachedSheet == nil
  }

  private var canRotate: Bool {
    guard canReopen, !streamFailing, pendingResizes == 0 else { return false }
    let current = mode()
    guard window.resizeState.canRotate(current, drawn: input.sourceSize) else { return false }
    // Older guests have no display watch. Otherwise wait for Android to catch up
    // and let its own pending quarter turn take precedence.
    guard displayGuest != nil else { return true }
    guard let display = currentDisplay else { return false }
    return display.width == current.width && display.height == current.height
      && (display.rotation == 0 || display.rotation == 180)
  }

  /// A nil lease shows the existing primary display. Never unplug or resize it.
  init(
    runtime: URL, route: EngineRoute, control: EngineControl, managed: Bool, title: String,
    lease: DisplayLease? = nil, refreshRate: Int? = nil, link: ManagerLink? = nil
  ) {
    self.managed = managed
    self.runtime = runtime
    self.refreshRate = refreshRate
    self.lease = lease
    index = lease?.index ?? 0
    self.control = control
    self.route = route
    self.link = link
    let available = NSScreen.main?.visibleFrame.size ?? NSSize(width: 960, height: 800)
    let box = NSRect(origin: .zero, size: FirstWindowSize.on(visibleHeight: available.height))
    drops = DropView(frame: box)
    input = InputView(frame: box, display: index, control: control)
    typing = TextInputSession(
      guest: GuestClient(route: route), port: index, hasOwnConnection: link != nil)
    frames = FrameDisplayView(frame: box)
    controls = WindowControls(input: input, control: control)
    surfaces = WindowSurfaces(window: index, frames: frames, control: control)
    captures = WindowCaptures(frames: frames)
    window = WindowHost(
      contentRect: box, styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    status = WindowStatus(window: window, frames: frames, control: control, display: index)
    super.init()
    window.title = title
    captures.appName = title
    captures.onChange = { [weak self] in
      self?.status.recordingSince = self?.captures.recordingSince
    }
    captures.onError = { [weak self] in self?.showError($0, title: $1) }
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.managed, .fullScreenPrimary, .fullScreenAllowsTiling]
    window.backgroundColor = .black
    window.contentView = drops
    input.autoresizingMask = [.width, .height]
    drops.addSubview(input)
    window.delegate = self
    window.tabbingMode = .disallowed
    window.center()
    controls.placementChanged = { [weak self] in
      guard let self, !closing else { return }
      accessibilityWatch?.setPaused(paused || controls.mode == .place)
      updateMessage()
      focusContent()
    }
    input.postsFrameChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(alignControls(_:)), name: NSView.frameDidChangeNotification,
      object: input)
    controls.onError = { [weak self] in self?.showError($0, title: "Cannot load game controls") }
    frames.frame = input.bounds
    frames.autoresizingMask = [.width, .height]
    input.isInputEnabled = false
    frames.onLayoutInstalled = { [weak self] in
      self?.setSourceSize(.zero)
      self?.updateMessage()
    }
    input.onClickWithoutLayout = { [weak self] in self?.updateMessage(clicked: true) }
    input.onKeyboardFocusNeeded = { [weak self] in
      self?.needsKeyboardFocus = true
      self?.updateMessage()
    }
    input.onContentClick = { [weak self] in
      self?.needsKeyboardFocus = false
      self?.updateMessage()
    }
    input.onFocusLost = { [weak self] in
      self?.clipboardTask?.cancel()
      self?.controls.focusLost()
      if self?.needsKeyboardFocus == true {
        self?.needsKeyboardFocus = false
        self?.updateMessage()
      }
    }
    input.onCopyText = { [weak self] in self?.copyText(to: $0) }
    // Text input: Android's input method types for this window while one of its editors has
    // input. See Runtime/Input/TextInput.swift.
    typing.delegate = input
    input.textInput = typing
    typing.start()
    input.addSubview(frames)
    message.textColor = .white
    message.drawsBackground = true
    message.backgroundColor = .black.withAlphaComponent(0.75)
    message.alignment = .center
    message.maximumNumberOfLines = 0
    message.lineBreakMode = .byWordWrapping
    // A long message must wrap. At its usual priority it widens the window, and
    // Android then lays out again for the new size.
    message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    message.translatesAutoresizingMaskIntoConstraints = false
    input.addSubview(message)
    NSLayoutConstraint.activate([
      message.centerXAnchor.constraint(equalTo: input.centerXAnchor),
      message.centerYAnchor.constraint(equalTo: input.centerYAnchor),
      message.widthAnchor.constraint(lessThanOrEqualTo: input.widthAnchor, multiplier: 0.85),
    ])
    // Android System stays on display 0, but its panel can rotate too.
    if index == 0 { watchDisplays(GuestClient(route: route)) }
  }

  /// `display` is Android's logical ID, which a relaunch can change. A reopen
  /// that resolves to the same ID keeps its watch.
  private func watchAccessibility(_ guest: GuestClient, display: Int) {
    guard !closing, accessibilityWatch?.display != display else { return }
    accessibilityWatch?.stop()
    typing.start()
    accessibilityWatch = AccessibilityWatch(
      guest: guest, session: session, display: display, input: input
    ) { [weak self] in self?.currentDisplay }
    accessibilityWatch?.setPaused(paused || controls.mode == .place)
  }

  func show() {
    guard !closing else { return }
    if !paused { control.wakeDisplay() }
    if !window.finishRestoration() {
      if window.isMiniaturized { window.deminiaturize(nil) }
      window.makeKeyAndOrderFront(nil)
      focusContent()
    }
    if !watching {
      watching = true
      control.post(.touch(display: index, contacts: []))
      for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
        NotificationCenter.default.addObserver(
          self, selector: #selector(visibilityChanged(_:)), name: name, object: NSApp)
      }
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(spaceChanged(_:)), name: NSWorkspace.activeSpaceDidChangeNotification,
        object: nil)
      WindowEvents.shared.show(self)
    }
    visibilityChanged()
    if launched, lease != nil { NotificationRelay.windowReady(port: index) }
  }

  var visibleDisplay: Int? {
    !closing && !NSApp.isHidden && window.isVisible && !window.isMiniaturized
      && window.occlusionState.contains(.visible) ? index : nil
  }

  @objc private func spaceChanged(_ notification: Notification? = nil) {
    if !window.isOnActiveSpace { inputWait.hiddenReason = .space }
  }

  @objc private func visibilityChanged(_ notification: Notification? = nil) {
    guard watching, !closing else { return }
    let wasVisible = visible
    visible = visibleDisplay != nil
    onVisibilityChange?(window.isMiniaturized ? .minimized : (visible ? .visible : .covered))
    if visible != wasVisible {
      status.isVisible = visible
      surfaces.visibilityChanged(visible)
    }
    defer {
      if visible != wasVisible { updateMessage(cause: inputWait.hiddenReason) }
    }
    if let subscriptions = WindowEvents.shared.update(self), wasVisible && !visible {
      if !subscriptions.contains(index) { frames.didUnsubscribe() }
      // Rules 20 to 22 of SurfaceProtocol: a hidden window keeps its accepted
      // pool. The producer publishes nothing meanwhile and gives a current frame
      // when this window is seen again, in the same pool. So the pool stays
      // mapped, and so does the input size, because the pool has shown its first
      // frame and no later one would set the size again.
      if frames.hasSurfaces {
        input.releaseInput()
        return
      }
      // The window can still be seen, in Mission Control or as it is uncovered,
      // so it keeps its last picture. The layout may change while nobody
      // watches, so touches wait for the one that comes with the next frame.
      inputWait.hiddenReason = controls.editorIsFrontmost ? .editor : .uncover
      spaceChanged()
      setSourceSize(.zero)
      frames.releaseLayoutKeepingPicture()
    }
  }

  /// The manager owns this display's lock and publishes its accessibility grants.
  func sessionPublished(_ id: UUID) {
    guard !closing, session == nil || session == id else { return }
    session = id
    surfaces.found(session: id)
    accessibilityWatch?.sessionPublished(id)
  }
  /// From `WindowEvents`, once the stream that carries surface offers is open.
  func engineAnswered(_ features: Set<String>) {
    guard !closing else { return }
    surfaces.found(features: features)
    controls.engineHasMotion = features.contains(EngineCommand.motionFeature)
    status.engineHasStats = features.contains(EngineStats.feature)
  }

  @objc private func alignControls(_ notification: Notification) { controls.alignPlacement() }

  private func focusContent() {
    if let placement = controls.placement {
      window.makeFirstResponder(placement)
    } else {
      window.makeFirstResponder(input)
    }
  }

  func placeGameControls() { if canPlaceGameControls { controls.edit(overGame: true) } }

  func editGameControls() { if canEditGameControls { controls.edit() } }
  func toggleGameControls() { if canToggleGameControls { controls.toggle() } }
  func shake() { if canShake { controls.shake() } }
  /// False when the user cancels, to keep unsaved game controls.
  func confirmQuit() -> Bool {
    controls.confirmClose { NSApp.terminate(nil) }
  }

  func toggleMetrics() { status.toggleRates() }

  func screenshot(to destination: WindowCaptures.Destination) {
    if canCapture { captures.screenshot(to: destination) }
  }

  /// Starts a recording at the display's size, or stops the one that runs.
  func toggleRecording() {
    if captures.isRecording {
      captures.stopRecording()
    } else if canStartRecording {
      captures.startRecording(size: input.sourceSize)
    }
  }

  func open(_ app: GuestApp, guest: GuestClient) {
    guard lease != nil, !requestedDisplay else { return }
    ClipboardSyncMonitor.shared.attachLauncher()
    window.canRotateDisplay = { [weak self] in self?.canRotate == true }
    window.prepare(for: app.id.text)
    show()
    controls.start(package: app.package, title: window.title)
    status.restore()
    window.resizeState.stopSettling()
    let initial = mode()
    _ = window.resizeState.request(initial)
    requestedDisplay = true
    launch(app, guest: guest, initial: initial)
  }

  func reopen(_ app: GuestApp, guest: GuestClient) {
    guard canReopen else { return }
    show()
    launch(app, guest: guest, initial: nil)
  }

  /// How long a window looks before it says that it has no display, if it can't
  /// repair it. That is about as long as the repairs take.
  private static let looksWithoutRepair = 40

  /// The reason goes to the log. Android's words for it mean nothing to a person.
  private func showMissingDisplay(_ refusal: GuestError?) {
    displayMissing = true
    updateMessage()
    if managed, let refusal { EngineLog.recordWindowFailure(refusal, in: runtime) }
  }

  /// Resolve the port again on every launch. Android can assign a new logical ID.
  private func launch(_ app: GuestApp, guest: GuestClient, initial: DisplayMode?) {
    launched = false
    waitingForPort = false
    waitingForUnlock = false
    displayMissing = false
    updateMessage()
    let changes = PanelChanges(guest: guest) { [control] in try await control.perform($0) }
    launchTask = Task { [weak self, index] in
      defer { self?.launchTask = nil }
      var reopenDetail: String?
      do {
        var size: (PanelChanges.Size, rate: Int)?
        if let initial {
          let wanted = PanelChanges.Size(width: initial.width, height: initial.height)
          size = (wanted, initial.rate)
          _ = try await changes.plug(index, wanted, rate: initial.rate)
        }
        var repairs = PanelRepairs()
        var looks = 0
        var refusal: GuestError?
        while self?.closing == false {
          try Task.checkCancellation()
          if self?.paused == true {
            try await Task.sleep(for: .seconds(1))
            continue
          }
          let previous = self?.accessibilityWatch
          let devices: [GuestDisplayState]
          do {
            devices = try await guest.displayStates()
          } catch GuestError.replyTooLarge {
            self?.displayReadFailed(.replyTooLarge)
            try await Task.sleep(for: .milliseconds(150))
            continue
          } catch GuestError.invalidReply {
            self?.displayReadFailed(.invalidReply)
            try await Task.sleep(for: .milliseconds(150))
            continue
          } catch let refused as GuestError where self?.link != nil && refused.isUnknownOperation {
            // Android says this until it has the display, and also if it never will.
            devices = []
            refusal = refused
          }
          try Task.checkCancellation()
          let display = GuestDisplayState.confirmed(on: index, in: devices)
          if let previous, self?.accessibilityWatch === previous, previous.display != display?.id {
            // A reopen can learn of a disconnect before the display stream does.
            self?.forgetDisplay()
            // Reconnect for a full snapshot even if the port returns with
            // the same id before Android sends a change.
            if let task = self?.displayTask {
              task.cancel()
              self?.displayTask = nil
              self?.watchDisplays(guest)
            }
          }
          if display == nil, devices.contains(where: { $0.port == index && $0.id > 0 }) {
            throw PlayerError("Android reported an ambiguous display assignment.")
          }
          // Nothing in here goes on to the repair below, which is only for a display
          // that Android doesn't list.
          if let display {
            self?.displayMissing = false
            guard self?.paused == false else { continue }
            // A repair came to its end only halfway. No later resize would see that,
            // because this window has asked for the right size already.
            if let size, let attempt = repairs.next(for: .wrongSize),
              PanelChanges.isHalfRepaired(
                PanelChanges.Size(width: display.width, height: display.height), wanted: size.0)
            {
              let outcome = try await changes.repair(
                index, size.0, rate: size.rate, attempt: attempt)
              repairs.record(outcome, of: .wrongSize)
              continue
            }
            if initial != nil, display.supportsChanges, let density = self?.density,
              display.density != density
            {
              // Give the activity its target size on its first layout. The watch
              // reconciles a screen change or a failed write after launch.
              try? await guest.setDensity(density, for: display)
              try Task.checkCancellation()
              guard self?.paused == false else { continue }
            }
            do {
              if let link = self?.link {
                try await link.request(.launch)
              } else {
                try await guest.launch(app, display: display.id)
              }
            } catch GuestError.locked {
              try Task.checkCancellation()
              if self?.waitingForUnlock == false {
                self?.waitingForUnlock = true
                self?.updateMessage()
                self?.onUnlockNeeded?()
              }
              // Only a confirmed lock denial means launch has not taken effect.
              try await Task.sleep(for: .seconds(1))
              continue
            } catch where initial == nil {
              reopenDetail = BootFailure.reopenAdvice(error)
              throw error
            }
            try Task.checkCancellation()
            self?.waitingForUnlock = false
            self?.launched = true
            NotificationRelay.windowReady(port: index)
            // A watch can already have reported a newer id during launch.
            // Only guests without a display stream need the launch id here.
            if display.supportsChanges {
              self?.watchDisplays(guest)
            } else if self?.displayTask == nil {
              self?.watchAccessibility(guest, display: display.id)
            }
            self?.drops.attach(guest: guest, link: self?.link, package: app.package, port: index) {
              [weak self] in self?.canReopen == true && self?.controls.mode == .play
            }
            self?.updateMessage()
            self?.resize()
            return
          }
          if self?.waitingForPort == false {
            self?.waitingForPort = true
            self?.updateMessage()
          }
          // Android dropped the news of this display, or is only slow. Look for a
          // second between the tries.
          if let size, self?.paused == false, looks.isMultiple(of: 7),
            let attempt = repairs.next(for: .missing)
          {
            let outcome = try await changes.repair(
              index, size.0, rate: size.rate, attempt: attempt)
            repairs.record(outcome, of: .missing)
          }
          looks += 1
          // It goes on looking all the same. Without a size there is nothing to repair, as
          // when the app opens again.
          if self?.displayMissing == false,
            size == nil ? looks >= Self.looksWithoutRepair : repairs.isMissingForLong
          {
            self?.showMissingDisplay(refusal)
          }
          try await Task.sleep(for: .milliseconds(150))
        }
      } catch is CancellationError {
        return
      } catch {
        guard let self, !self.closing, !Task.isCancelled else { return }
        if initial == nil {
          // A failed explicit reopen must leave the existing window usable.
          self.waitingForUnlock = false
          self.launched = true
          self.updateMessage()
          self.resize()
          self.showError(error, title: "Cannot reopen \(app.label)", detail: reopenDetail)
        } else {
          self.present(error)
        }
      }
    }
  }

  private var reportedDisplayFailure = false

  private func displayReadFailed(_ error: GuestError) {
    guard !reportedDisplayFailure, !Task.isCancelled else { return }
    reportedDisplayFailure = true
    showError(PlayerError("Emulatte couldn’t read the display list. It will try again automatically."),
              title: "Couldn’t update Android displays")
  }

  private func watchDisplays(_ guest: GuestClient) {
    guard displayTask == nil else { return }
    displayGuest = guest
    displayTask = Task { [weak self] in
      defer { if !Task.isCancelled { self?.displayTask = nil } }
      while !Task.isCancelled {
        do {
          try await guest.watchDisplays(onFailure: { [weak self] error in
            await self?.displayReadFailed(error)
          }) { [weak self] states in
            await self?.receiveDisplays(states)
          }
        } catch {
          guard !Task.isCancelled else { return }
          self?.forgetDisplay()
          if case GuestError.rejected("unknown operation") = error, self?.index == 0 {
            // Guests that predate display watches still have Android System.
            self?.watchAccessibility(guest, display: 0)
            return
          }
          // On a connection of its own, a window is refused while its display is gone.
          // It asks again for as long as it is open.
          if case GuestError.rejected = error,
            self?.link == nil || (error as? GuestError)?.isUnknownOperation != true
          {
            return
          }
          if case GuestError.invalidReply = error { return }
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
      }
    }
  }

  private func forgetDisplay() {
    // A reconnect can change the logical ID or lose a density acknowledgement.
    // The pending rotation belongs to the leased port, which hasn't changed.
    if let accessibilityWatch {
      accessibilityWatch.stop()
      self.accessibilityWatch = nil
      input.displayDisconnected()
      // Also cancel writes already queued on the text socket. Attaching
      // again gives us the editor on the newly confirmed display.
      typing.stop()
    }
    currentDisplay = nil
    densityChange.observe(nil)
    window.onInterfaceSizeChange = nil
  }

  private func receiveDisplays(_ states: [GuestDisplayState]) {
    guard !closing, !Task.isCancelled, let guest = displayGuest else { return }
    reportedDisplayFailure = false
    guard let display = GuestDisplayState.confirmed(on: index, in: states),
      let degrees = display.rotation
    else {
      forgetDisplay()
      return
    }
    guard currentDisplay != display || densityChange.pending != nil else { return }
    if let old = accessibilityWatch, old.display != display.id { forgetDisplay() }
    if currentDisplay?.id != display.id {
      densityChange.observe(nil)
      if index != 0 { window.onInterfaceSizeChange = { [weak self] in self?.updateDensity() } }
    }
    let previous = currentDisplay
    currentDisplay = display
    if let previous,
      previous.rotation != degrees || previous.width != display.width
        || previous.height != display.height
    {
      input.guestAccessibility?.pictureChanged()
    }
    watchAccessibility(guest, display: display.id)
    guard index != 0, let mode = window.resizeState.last else { return }
    densityChange.observe(display.density)
    window.rotation.observe(
      degrees: degrees, pixels: CGSize(width: display.width, height: display.height),
      requested: mode)
    resize()
  }

  private var density: Int { window.interfaceSize.density(scale: window.backingScaleFactor) }

  private func updateDensity() {
    guard !closing, !paused, launched, densityTask == nil,
      let guest = displayGuest, let display = currentDisplay else { return }
    let target = density
    // Finish one write before sending the next, even if the window crossed
    // back to the first screen while Android was applying the previous scale.
    guard densityChange.request(target, reported: display.density) else { return }
    densityTask = Task { [weak self] in
      var failure: Error?
      do {
        try await guest.setDensity(target, for: display)
      } catch {
        failure = error
      }
      guard let self else { return }
      self.densityTask = nil
      if self.densityChange.finish(wanted: self.density, failed: failure != nil) {
        self.updateDensity()
      } else if let failure {
        self.showError(failure, title: "Cannot change interface size")
      }
    }
  }

  private var launched = false
  private var hasFrame = false
  private static let inputLog = Logger(subsystem: "org.local.emulatte", category: "InputWait")
  private var inputWait = InputWait()
  private var waitTask: Task<Void, Never>?
  private var paused = false
  private var streamFailing = false

  /// The engine keeps dropping this window's events. The last picture stays,
  /// under a message, while `WindowEvents` goes on trying.
  func setStreamFailing(_ value: Bool) {
    guard streamFailing != value else { return }
    streamFailing = value
    updateMessage()
  }

  func setPaused(_ value: Bool) {
    paused = value
    captures.setPaused(value)
    status.isPaused = value
    accessibilityWatch?.setPaused(value || controls.mode == .place)
    if value { drops.cancel() }
    updateMessage()
    if !value, currentDisplay != nil { resize() }
  }

  private func updateMessage(cause: InputWait.Reason = .resize, clicked: Bool = false) {
    guard !closing else { return }
    let active = !paused && !streamFailing && hasFrame && (index == 0 || launched)
    let ready = input.sourceSize != .zero
    // TouchMapping rejects clicks without coordinates. Keep the keyboard,
    // composition and controller active while the next picture arrives.
    input.isInputEnabled = controls.mode.acceptsInput(active: active)
    controls.availability.hasLivePicture = launched && input.isInputEnabled && input.pictureSize != .zero
    let previous = inputWait.deadline
    if let gap = inputWait.update(
      visible: visible, active: active, inputReady: ready, cause: cause, key: window.isKeyWindow,
      clicked: clicked, now: .now)
    {
      let milliseconds = gap.duration / Duration.milliseconds(1)
      Self.inputLog.notice(
        "Input gap \(gap.reason.rawValue, privacy: .public) \(milliseconds) ms shown \(gap.showedMessage ? 1 : 0) rejected \(gap.rejectedClick ? 1 : 0)")
    }
    let waiting = inputWait.message
    if inputWait.deadline != previous {
      waitTask?.cancel()
      waitTask = nil
      if let deadline = inputWait.deadline {
        waitTask = Task { [weak self] in
          do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
          self?.updateMessage()
        }
      }
    }
    if paused {
      message.stringValue = "Android is paused"
    } else if waitingForUnlock {
      message.stringValue =
        "Unlock Android System to open \(window.title).\nChoose Window > Show Android System to return to it."
    } else if streamFailing {
      message.stringValue =
        "This window lost its connection to Android.\nEmulatte is trying again."
    } else if !launched && displayMissing {
      message.stringValue =
        "Android hasn’t opened a display for \(window.title) yet.\nIf this stays, close the window and open the app again."
    } else if !launched && waitingForPort {
      message.stringValue =
        "Opening \(window.title)…\nCheck Android System for prompts."
    } else if index != 0 && !launched {
      message.stringValue = "Opening \(window.title)…"
    } else if !hasFrame {
      message.stringValue = index == 0 ? "Waiting for Android System…" : "Waiting for \(window.title)…"
    } else if let waiting {
      if message.stringValue != waiting { message.stringValue = waiting }
    } else if needsKeyboardFocus {
      message.stringValue = "Click inside this window to type"
    }
    message.isHidden = active && waiting == nil && !needsKeyboardFocus
    if let announcement = inputWait.announcement(for: window.title) {
      NSAccessibility.post(
        element: window, notification: .announcementRequested,
        userInfo: [
          .announcement: announcement,
          .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }
  }

  private func copyText(to destination: InputView.ClipboardDestination) {
    guard clipboardTask == nil, input.isFocusedForTyping, !closing else { return }
    guard let record = SessionRecord.current(), record.runtime == runtime else {
      showError(PlayerError("Wait until Android is connected and unlocked."), title: "Cannot copy text")
      return
    }
    clipboardTask = Task { [weak self] in
      defer { self?.clipboardTask = nil }
      do {
        let count = try await TextTransfer.copy(
          to: destination, using: record.guest, board: .general
        ) {
          [weak self] in
          self?.input.isFocusedForTyping == true && SessionRecord.current()?.id == record.id
        }
        if let count { ClipboardSyncMonitor.shared.skipChange(count) }
      } catch is CancellationError {
        return
      } catch {
        if !Task.isCancelled { self?.showError(error, title: "Cannot copy text") }
      }
    }
  }

  private func showError(_ error: Error, title: String, detail: String? = nil) {
    guard !closing, window.attachedSheet == nil else { return }
    let alert = NSAlert()
    alert.messageText = title
    if managed { EngineLog.recordWindowFailure(error, in: runtime) }
    alert.informativeText = detail ?? BootFailure.connection(error, labels: .current)
    alert.beginSheetModal(for: window)
  }

  func handle(_ event: EngineEvent) throws {
    guard !closing else { return }
    switch event {
    case .layout(let info) where info.display == index:
      if managed { ManagedFrameNames.record(info, in: runtime) }
      let layout = FrameLayout(
        generation: info.generation, width: info.width, height: info.height,
        bytesPerRow: info.bytesPerRow, pixelFormat: info.pixelFormat == .rgba ? .rgba : .bgra)
      do {
        try frames.map(sharedMemoryName: info.sharedMemoryName, layout: layout)
      } catch FrameDisplayError.openFailed(errno: ENOENT) {
        return
      }
      frames.onFirstFrame = { [weak self] in
        self?.showedFirstFrame(width: info.width, height: info.height)
      }
    case .frame(let display, _) where display == index:
      if window.occlusionState.contains(.visible) { frames.signalNewFrame() }
    case .surfacePool(let offer):
      surfaces.take(offer) { [weak self] in
        self?.showedFirstFrame(width: offer.width, height: offer.height)
      }
    case .surfaceFrame(let frame): surfaces.take(frame)
    case .framesOff(let display) where display == index:
      input.releaseInput()
      setSourceSize(.zero)
      input.pictureSize = .zero
      controls.alignPlacement()
      frames.releaseLayout()
      window.guestPixels = .zero
      hasFrame = false
      updateMessage()
    case .paused: setPaused(true)
    case .resumed: setPaused(false)
    default: break
    }
  }

  /// The size in pixels of the picture the user sees, or zero while there is none.
  private func setSourceSize(_ size: CGSize) {
    input.sourceSize = size
    controls.displaySizeChanged()
  }

  /// A layout's first frame is on screen, so input may use its size.
  private func showedFirstFrame(width: Int, height: Int) {
    guard !closing else { return }
    setSourceSize(CGSize(width: width, height: height))
    input.pictureSize = input.sourceSize
    controls.alignPlacement()
    window.guestPixels = input.sourceSize
    hasFrame = true
    updateMessage()
  }

  private func mode() -> DisplayMode {
    let hz = refreshRate ?? window.screen?.maximumFramesPerSecond ?? 60
    return DisplayMode(points: input.bounds.size, scale: window.backingScaleFactor, rate: hz)
  }

  /// During a live drag Core Animation scales the current drawable. Change
  /// Android's mode when the drag ends so activities need only one relayout.
  private func resize() {
    guard !closing else { return }
    window.updateLiveResize()
    input.frame = window.displayRect
    if currentDisplay != nil, launched, !paused, !window.inLiveResize,
      window.followRotation(mode: mode())
    {
      input.frame = window.displayRect
    }
    window.rememberFrame()
    updateDensity()
    guard launched, !window.inLiveResize, let next = window.resizeState.request(mode()) else {
      return
    }
    pendingResizes += 1
    control.post(next.command(index)) { [weak self] result in
      Task { @MainActor in
        guard let self else { return }
        self.pendingResizes -= 1
        if case .failure(let error) = result { self.present(error) }
      }
    }
  }

  func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame: NSRect) -> NSRect {
    self.window.standardFrame(in: window.screen?.visibleFrame ?? defaultFrame)
  }

  func windowDidMove(_ notification: Notification) { window.rememberFrame() }
  func windowDidResize(_ notification: Notification) {
    window.updateLiveResize()
    if !window.inLiveResize {
      let step = window.resizeState.beginStep()
      Task { [weak self] in
        try? await Task.sleep(for: DisplayResize.settleDelay)
        if let self, self.window.resizeState.settle(step) { self.resize() }
      }
    }
    resize()
  }
  func windowDidEndLiveResize(_ notification: Notification) { resize() }
  // Also covers a drag that the Mac's sleep interrupted.
  func windowDidChangeOcclusionState(_ notification: Notification) {
    visibilityChanged()
    resize()
  }
  func windowDidMiniaturize(_ notification: Notification) { visibilityChanged() }
  func windowDidDeminiaturize(_ notification: Notification) { visibilityChanged() }
  func windowDidChangeBackingProperties(_ notification: Notification) { resize() }
  func windowDidChangeScreen(_ notification: Notification) { resize() }

  func windowWillEnterFullScreen(_ notification: Notification) {
    window.rememberFrame()
    window.resizeState.phase = .entering
    window.applyWindowLevel()
    window.applyAspect()
  }

  func windowWillExitFullScreen(_ notification: Notification) {
    window.resizeState.phase = .exiting
  }

  private func finishTransition(_ phase: DisplayResize.Phase) {
    window.resizeState.phase = phase
    if phase == .windowed { window.rotation.exitFullScreen() }
    window.applyWindowLevel()
    window.applyAspect()
    resize()
  }

  func windowDidEnterFullScreen(_ notification: Notification) { finishTransition(.fullScreen) }
  func windowDidExitFullScreen(_ notification: Notification) { finishTransition(.windowed) }
  func windowDidFailToEnterFullScreen(_ window: NSWindow) { finishTransition(.windowed) }
  func windowDidFailToExitFullScreen(_ window: NSWindow) { finishTransition(.fullScreen) }
  func windowWillBeginSheet(_ notification: Notification) {
    controls.availability.hasGameSheet = true
  }

  func windowDidEndSheet(_ notification: Notification) {
    controls.availability.hasGameSheet = false
  }

  func windowDidBecomeKey(_ notification: Notification) {
    focusContent()
    if inputWait.showing { updateMessage() }
  }
  /// The close button asks about unsaved game controls. `close()` does not.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    controls.confirmClose { [weak self] in self?.window.performClose(nil) }
  }

  func close() {
    guard !closing else { return }
    endSheets()
    window.close()
  }

  /// AppKit refuses to quit while a sheet is open and never asks the delegate.
  func endSheets() {
    for sheet in window.sheets { window.endSheet(sheet, returnCode: .abort) }
  }

  /// Android powers off and restarts by ending the engine, which can close these
  /// sockets before the manager says that the session is over.
  private func connectionLost() async {
    guard !closing else { return }
    controls.focusLost()
    let engineAnswers =
      (try? await control.perform(.touch(display: index, contacts: []))) != nil
    if engineAnswers {
      present(PlayerError(
        "Android stopped sending updates to this window. This window will close. Try opening it again."))
    } else {
      close()
    }
  }

  func present(_ error: Error) {
    guard !closing, !(error is CancellationError) else { return }
    if case GuestError.replyTooLarge = error {
      showError(error, title: "Couldn’t update the Android window")
      return
    }
    if case EngineError.replyTooLarge = error {
      showError(error, title: "Couldn’t update the Android window")
      return
    }
    if case EngineError.disconnected = error {
      Task { await connectionLost() }
      return
    }
    guard !showingError else { return }
    showingError = true
    let alert = NSAlert()
    alert.messageText = "Cannot display \(window.title)"
    if managed { EngineLog.recordWindowFailure(error, in: runtime) }
    alert.informativeText = BootFailure.connection(error, labels: .current)
    alert.beginSheetModal(for: window) { [weak self] response in
      if response != .abort { self?.close() }
    }
  }

  private func releaseDisplay() {
    lease?.markDisconnected()
    lease = nil
  }

  func windowWillClose(_ notification: Notification) {
    guard !closing else { return }
    let savePlacement = window.finishPlacement()
    closing = true
    controls.availability.hasLivePicture = false
    waitTask?.cancel()
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    accessibilityWatch?.stop()
    accessibilityWatch = nil
    drops.cancel()
    captures.close()
    status.stop()
    let saveDraft = controls.close()
    launchTask?.cancel()
    displayTask?.cancel()
    densityTask?.cancel()
    window.onInterfaceSizeChange = nil
    clipboardTask?.cancel()
    input.isInputEnabled = false
    typing.stop()
    input.textInput = nil
    WindowEvents.shared.close(self)
    frames.releaseLayout()
    Task { [self] in
      // Closing a dead control connection releases pending calls. Leave the
      // lease marked for the manager if the display-off reply never arrived.
      // Keep the lock until the engine has processed the final input and off.
      var deadline: Task<Void, Never>?
      do {
        if requestedDisplay {
          let changes = PanelChanges(guest: GuestClient(route: route)) { [control] in
            try await control.perform($0)
          }
          // The manager answers a window for as long as it has its lock, and this asks
          // it whether Android has let go. Without a link, others can have it at once.
          let unplugging = Task { [link] in
            try await changes.unplug(index) { [weak self] in
              if link == nil { await self?.releaseDisplay() }
            }
            releaseDisplay()
          }
          deadline = Task { [control] in
            // Time asleep doesn't count, as for the change itself.
            do {
              try await Task.sleep(for: .seconds(10), clock: .suspending)
            } catch { return }
            control.close()
            // It can still be waiting for its turn. The manager has time for that.
            unplugging.cancel()
          }
          try await unplugging.value
        } else {
          try? await control.perform(.touch(display: index, contacts: []), timeout: .seconds(10))
          releaseDisplay()
        }
      } catch {
        // The manager retries with its own connection when this launcher exits.
      }
      control.close()
      lease = nil
      deadline?.cancel()
      await savePlacement?.value
      await saveDraft?.value
      onClose?()
    }
  }
}

// Text input: PlayerCore and PlayerInput do not import each other, so the two ends meet here.
// The session has the channel's methods and the view has the delegate's.
extension TextInputSession: TextInputChannel {}
extension InputView: TextInputSessionDelegate {}
