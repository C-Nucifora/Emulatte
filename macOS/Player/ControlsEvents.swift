import AppKit
import Carbon.HIToolbox
import GameControls
import IOKit.hidsystem
import QuartzCore

/// Feeds one window's AppKit events to its `ControlsSession`, holds the cursor
/// for mouse-look and ticks the session once per refresh.
///
/// It reads events through a local monitor, ahead of the view, and passes on
/// whatever the session does not use. Call `stop()` before letting go of it.
@MainActor
final class ControlsEvents: NSObject {
  /// The key above Tab. ISO keyboards report a different code for it.
  static var toggleKey: UInt16 {
    Int(KBGetLayoutType(Int16(LMGetKbdType()))) == kKeyboardISO
      ? UInt16(kVK_ISO_Section) : ControlsSession.defaultToggleKey
  }

  private let session: ControlsSession
  private let center: NotificationCenter
  private let workspaceCenter: NotificationCenter
  private weak var view: NSView?
  private var monitor: Any?
  private var link: CADisplayLink?
  private var progress: [ControlsSession.MacroProgress] = []
  private var badge: MacroBadge?
  private var trackingMenus = Set<ObjectIdentifier>()
  private weak var capturedWindow: NSWindow?
  private var isCursorHeld = false
  private var hadMouseMoved = false
  private var skipsNextMove = false
  /// Held keys the system reported as down when pressed, so that a missed key
  /// up can be found. Events made by software are not reported.
  private var watchedKeys: Set<UInt16> = []
  /// Asked before each press. False while the window must not send input, such
  /// as while Android is paused.
  var isAllowed: () -> Bool = { true }
  /// Asked for each key. While the window types text, the keyboard belongs to
  /// typing. See `KeyOrder`.
  var typing: () -> KeyOrder.Typing = { .off }
  private var order = KeyOrder()
  var usedKeys: Set<UInt16> { order.usedKeys }

  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  /// `view` is the one that shows the picture and has the keyboard.
  init(
    session: ControlsSession, view: NSView, center: NotificationCenter = .default,
    workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
  ) {
    self.center = center
    self.workspaceCenter = workspaceCenter
    self.session = session
    self.view = view
    super.init()
  }

  func start() {
    guard monitor == nil else { return }
    let mask: NSEvent.EventTypeMask = [
      .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
      .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp,
      .otherMouseDragged, .mouseMoved, .scrollWheel, .magnify, .rotate,
    ]
    monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
      guard let self else { return event }
      return self.filter(event)
    }
    for name in [
      NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification,
      NSWindow.willMiniaturizeNotification,
    ] {
      center.addObserver(self, selector: #selector(windowTookOver(_:)), name: name, object: nil)
    }
    center.addObserver(
      self, selector: #selector(visibilityChanged(_:)),
      name: NSWindow.didChangeOcclusionStateNotification, object: nil)
    center.addObserver(
      self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification,
      object: nil)
    for name in [
      NSApplication.willResignActiveNotification, NSApplication.didResignActiveNotification,
      NSApplication.willHideNotification,
    ] {
      center.addObserver(self, selector: #selector(appTookOver(_:)), name: name, object: nil)
    }
    // A hidden view's display link can stop before the next focus check.
    // Spaces and session changes arrive on the workspace center.
    for name in [
      NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
    ] {
      workspaceCenter.addObserver(
        self, selector: #selector(appTookOver(_:)), name: name, object: nil)
    }
    // AppKit drops key ups while a menu is open.
    center.addObserver(
      self, selector: #selector(menuTracking(_:)), name: NSMenu.didBeginTrackingNotification,
      object: nil)
    center.addObserver(
      self, selector: #selector(menuTracking(_:)), name: NSMenu.didEndTrackingNotification,
      object: nil)
    session.onChange = { [weak self] in self?.sync() }
    sync()
  }

  /// Releases everything and gives the cursor back.
  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    self.monitor = nil
    center.removeObserver(self)
    workspaceCenter.removeObserver(self)
    trackingMenus = []
    watchedKeys = []
    order.reset()
    session.close()
    session.onChange = nil
    link?.invalidate()
    link = nil
    setCursorHeld(false)
  }

  /// A controller's state, for the host that reads it.
  func controller(_ state: ControllerState) -> Bool {
    guard isListening else { return false }
    return session.handle(state, at: now)
  }

  var isListening: Bool {
    guard monitor != nil, trackingMenus.isEmpty, NSApp.isActive,
      let view, let window = view.window else { return false }
    return window.isKeyWindow && window.attachedSheet == nil && window.firstResponder === view
      && isAllowed()
  }

  private func releaseAll() {
    watchedKeys = []
    order.reset()
    session.focusLost()
  }

  @objc private func windowTookOver(_ note: Notification) {
    if let window = view?.window, note.object as? NSWindow === window { releaseAll() }
  }

  private func canHoldCursor(in window: NSWindow) -> Bool {
    window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
      && window.isOnActiveSpace
  }

  @objc private func visibilityChanged(_ note: Notification) {
    guard let window = view?.window, note.object as? NSWindow === window else { return }
    if !canHoldCursor(in: window) { releaseAll() }
  }

  @objc private func windowWillClose(_ note: Notification) {
    if let window = view?.window, note.object as? NSWindow === window { stop() }
  }

  @objc private func appTookOver(_ note: Notification) { releaseAll() }

  @objc private func menuTracking(_ note: Notification) {
    guard let menu = note.object as? NSMenu else { return }
    if note.name == NSMenu.didBeginTrackingNotification {
      trackingMenus.insert(ObjectIdentifier(menu))
      releaseAll()
    } else {
      trackingMenus.remove(ObjectIdentifier(menu))
    }
  }

  // MARK: - Events

  /// Nil when the session used the event.
  private func filter(_ event: NSEvent) -> NSEvent? {
    guard let view, let window = view.window, event.window === window else { return event }
    // Releases always reach the session, so that nothing stays held.
    let isRelease =
      switch event.type {
      case .keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp, .flagsChanged: true
      default: false
      }
    let listening = isListening
    guard isRelease || listening else { return event }
    return uses(event, in: view, isListening: listening) ? nil : event
  }

  private func uses(_ event: NSEvent, in view: NSView, isListening: Bool) -> Bool {
    /// A captured cursor is parked over the picture. A free one may be on the
    /// title bar, which belongs to the window.
    var isOnPicture: Bool {
      view.bounds.contains(view.convert(event.locationInWindow, from: nil))
    }
    switch event.type {
    case .keyDown:
      return key(event.keyCode, isDown: true, isRepeat: event.isARepeat, flags: event.modifierFlags)
    case .keyUp:
      return key(event.keyCode, isDown: false, flags: event.modifierFlags)
    case .flagsChanged:
      return modifier(event, isListening: isListening)
    case .leftMouseDown, .rightMouseDown, .otherMouseDown:
      guard let button = Self.button(of: event), isOnPicture else { return false }
      return pointer(.buttonDown(button))
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      guard let button = Self.button(of: event) else { return false }
      return pointer(.buttonUp(button))
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      // The first movement after parking the cursor can carry the jump.
      if skipsNextMove {
        skipsNextMove = false
        return session.isPointerCaptured
      }
      return pointer(.moved(dx: event.deltaX, dy: event.deltaY))
    case .scrollWheel:
      // Momentum must not start gestures of its own.
      guard event.momentumPhase.isEmpty else { return session.isPointerCaptured }
      guard isOnPicture else { return false }
      return pointer(
        .scrolled(
          dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
          isPrecise: event.hasPreciseScrollingDeltas))
    case .magnify:
      return pointer(.magnified(event.magnification, phase: Self.phase(of: event)))
    case .rotate:
      return pointer(.rotated(degrees: Double(event.rotation), phase: Self.phase(of: event)))
    default:
      return false
    }
  }

  private func pointer(_ change: ControlsPointerEvent.Change) -> Bool {
    session.handle(ControlsPointerEvent(change, time: now))
  }

  private func key(
    _ code: UInt16, isDown: Bool, isRepeat: Bool = false, flags: NSEvent.ModifierFlags
  ) -> Bool {
    let event = ControlsKeyEvent(
      code: code, isDown: isDown, isRepeat: isRepeat, hasCommand: flags.contains(.command),
      time: now)
    let used = order.route(event, to: session, typing: typing())
    if !isDown {
      watchedKeys.remove(code)
    } else if used && !isRepeat && CGEventSource.keyState(.combinedSessionState, key: code) {
      watchedKeys.insert(code)
    }
    sync()
    return used
  }

  /// Each modifier's own bit, its twin's bit and the flag they share.
  private static let modifiers: [Int: (own: Int32, twin: Int32, flag: NSEvent.ModifierFlags)] = [
    kVK_Shift: (NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK, .shift),
    kVK_RightShift: (NX_DEVICERSHIFTKEYMASK, NX_DEVICELSHIFTKEYMASK, .shift),
    kVK_Control: (NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK, .control),
    kVK_RightControl: (NX_DEVICERCTLKEYMASK, NX_DEVICELCTLKEYMASK, .control),
    kVK_Option: (NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK, .option),
    kVK_RightOption: (NX_DEVICERALTKEYMASK, NX_DEVICELALTKEYMASK, .option),
    kVK_Command: (NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK, .command),
    kVK_RightCommand: (NX_DEVICERCMDKEYMASK, NX_DEVICELCMDKEYMASK, .command),
    kVK_Function: (0, 0, .function),
  ]

  private func modifier(_ event: NSEvent, isListening: Bool) -> Bool {
    guard let masks = Self.modifiers[Int(event.keyCode)] else { return false }
    let flags = event.modifierFlags
    let raw = flags.rawValue
    // Events made by software may not say which side is down.
    let isDown =
      raw & UInt(masks.own) != 0
      || (raw & UInt(masks.own | masks.twin) == 0 && flags.contains(masks.flag))
    if isDown && !isListening { return false }
    let used = key(event.keyCode, isDown: isDown, flags: flags)
    // The view reads the whole modifier state from a release, so it must see
    // one even when a control used the key.
    return isDown && used
  }

  private static func button(of event: NSEvent) -> MouseButton? {
    switch event.type {
    case .leftMouseDown, .leftMouseUp: .left
    case .rightMouseDown, .rightMouseUp: .right
    default:
      switch event.buttonNumber {
      case 2: .middle
      case 3: .back
      case 4: .forward
      default: nil
      }
    }
  }

  private static func phase(of event: NSEvent) -> GameControls.GesturePhase {
    if event.phase.contains(.began) { return .began }
    return event.phase.isDisjoint(with: [.ended, .cancelled]) ? .changed : .ended
  }

  // MARK: - Ticks and cursor

  private func showProgress() {
    let next = session.repeatingMacros
    guard next != progress else { return }
    guard !next.isEmpty, let content = view?.window?.contentView else {
      badge?.removeFromSuperview()
      badge = nil
      progress = []
      return
    }
    let label = badge ?? MacroBadge(labelWithString: "")
    label.cell?.usesSingleLineMode = false
    label.maximumNumberOfLines = next.count
    label.stringValue = next.map { run in
      let count = run.repeatsLeft
      let remaining = count == 1 ? "1 repeat left" : "\(count) repeats left"
      return "\(remaining) · \(run.label)"
    }.joined(separator: "\n")
    progress = next
    guard badge == nil else { return }
    label.lineBreakMode = .byTruncatingTail
    label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    label.textColor = .white
    label.backgroundColor = .black.withAlphaComponent(0.75)
    label.drawsBackground = true
    label.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(label)
    NSLayoutConstraint.activate([
      label.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
      label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      label.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor),
    ])
    badge = label
  }

  private func sync() {
    showProgress()
    setCursorHeld(session.isPointerCaptured)
    let wantsTicks = session.needsTicks || !watchedKeys.isEmpty || isCursorHeld
    if !wantsTicks {
      link?.invalidate()
      link = nil
    } else if link == nil, let view {
      let next = view.displayLink(target: self, selector: #selector(step(_:)))
      link = next
      next.add(to: .main, forMode: .common)
    }
  }

  @objc private func step(_ sender: CADisplayLink) {
    guard isListening else { return releaseAll() }
    // AppKit can swallow a key up while it tracks something else.
    let missed = KeyOrder.missedReleases(
      of: watchedKeys, isSecureInputOn: IsSecureEventInputEnabled(),
      isDown: { CGEventSource.keyState(.combinedSessionState, key: $0) })
    let time = now
    watchedKeys.subtract(missed)
    order.releaseMissedKeys(missed, in: session, at: time)
    if session.needsTicks { session.tick(at: time) }
  }

  private func setCursorHeld(_ hold: Bool) {
    guard hold != isCursorHeld else { return }
    guard hold else {
      isCursorHeld = false
      CGAssociateMouseAndMouseCursorPosition(1)
      NSCursor.unhide()
      capturedWindow?.acceptsMouseMovedEvents = hadMouseMoved
      capturedWindow = nil
      skipsNextMove = false
      return
    }
    // Never hold the cursor for a window the user is not in.
    guard isListening, let view, let window = view.window, canHoldCursor(in: window),
      let primary = NSScreen.screens.first
    else { return session.releasePointerCapture() }
    // Clicks go to the window under the cursor, so park it on the picture.
    let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    let onScreen = window.convertPoint(toScreen: middle)
    let point = CGPoint(x: onScreen.x, y: primary.frame.maxY - onScreen.y)
    guard CGWarpMouseCursorPosition(point) == .success,
      CGAssociateMouseAndMouseCursorPosition(0) == .success
    else { return session.releasePointerCapture() }
    isCursorHeld = true
    capturedWindow = window
    NSCursor.hide()
    hadMouseMoved = window.acceptsMouseMovedEvents
    window.acceptsMouseMovedEvents = true
    skipsNextMove = true
  }
}

/// The game still gets clicks through the countdown.
private final class MacroBadge: NSTextField {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
