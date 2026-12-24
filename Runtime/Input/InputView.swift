import AppKit
import EngineClient

/// Sends the keyboard, mouse and trackpad input of one window to one guest
/// display.
///
/// Put the view that draws the display inside this one, filling its bounds, and
/// make this view the window's first responder. It handles only events that
/// AppKit delivers to its own window.
///
/// Keys and touches are released when the window stops being key, when the view
/// stops being first responder and when it leaves its window.
@MainActor
public final class InputView: NSView, NSMenuItemValidation {
  /// A paused guest buffers input, including key presses. Do not enqueue it.
  public var isInputEnabled = true {
    didSet { if oldValue && !isInputEnabled { releaseInput() } }
  }

  /// A bound key holds one finger down. The first binding for each key wins.
  /// An empty list leaves the whole keyboard available for typing.
  public var touchBindings: [TouchBinding] = [] {
    didSet {
      guard oldValue != touchBindings else { return }
      liftKeyTouches()
      bindingsByKey = Dictionary(
        touchBindings.lazy.map { ($0.keyCode, $0) }, uniquingKeysWith: { first, _ in first })
    }
  }

  public var onKeyboardFocusNeeded: (() -> Void)?
  public var onContentClick: (() -> Void)?
  public var onFocusLost: (() -> Void)?
  public enum ClipboardDestination { case mac, android }
  public var onCopyText: ((ClipboardDestination) -> Void)?
  private var clickedContent = false

  public var isFocusedForTyping: Bool {
    isInputEnabled && clickedContent && window?.isKeyWindow == true
      && window?.firstResponder === self
  }

  /// The engine has one keyboard. Making a Mac window key does not select
  /// Android's focused display. A content click is required on each switch.
  private func canType() -> Bool {
    guard isInputEnabled, window?.isKeyWindow == true else { return false }
    guard clickedContent else {
      onKeyboardFocusNeeded?()
      return false
    }
    return true
  }

  /// The display's size in pixels. Touches are ignored until this is set.
  public var sourceSize = CGSize.zero {
    didSet {
      // The same position now means another place in the guest.
      if sourceSize != oldValue { liftAllTouches() }
    }
  }

  private let display: Int
  private let control: EngineControl
  private let gamepad: GamepadInput

  private var keysDown: Set<UInt16> = []
  private var modifiersDown: Set<UInt16> = []
  private var isCapsLockOn = false

  private var bindingsByKey: [UInt16: TouchBinding] = [:]
  private var keyTouches: [KeyTouch] = []
  private var releaseCheck: Task<Void, Never>?
  private var pointerTouch: TouchContact?
  private var isMouseDown: Bool { pointerTouch != nil && !isScrolling }
  private var isScrolling = false
  /// Scrolling not yet sent because no finger is down.
  private var scrollTravel = CGVector.zero
  private var wheelEnd: Task<Void, Never>?

  public init(frame: NSRect, display: Int, control: EngineControl) {
    self.display = display
    self.control = control
    self.gamepad = GamepadInput(control: control)
    super.init(frame: frame)
  }

  @available(*, unavailable)
  public required init?(coder: NSCoder) {
    fatalError("InputView needs a display and an engine connection")
  }

  /// Releases every key and touch this view holds down in the guest.
  public func releaseInput() {
    clickedContent = false
    gamepad.setActive(false)
    releaseHeldInput()
    onFocusLost?()
  }

  private func releaseHeldInput() {
    releaseKeys()
    setModifiers([])
    setCapsLock(false)
    liftAllTouches()
  }

  /// Presses and releases Android's back key.
  public func sendBack() {
    guard canType() else { return }
    setModifiers([])
    tap(KeyMap.back)
  }

  @objc public func androidBack(_ sender: Any?) { sendBack() }
  @objc public func cut(_ sender: Any?) { edit("x") }
  @objc public func copy(_ sender: Any?) { edit("c") }
  @objc public func paste(_ sender: Any?) { edit("v") }
  @objc public override func selectAll(_ sender: Any?) { edit("a") }

  @objc public func copyTextToMac(_ sender: Any?) {
    if isFocusedForTyping { onCopyText?(.mac) }
  }

  @objc public func copyTextToAndroid(_ sender: Any?) {
    if isFocusedForTyping { onCopyText?(.android) }
  }

  public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(copyTextToMac(_:))
      || menuItem.action == #selector(copyTextToAndroid(_:))
    {
      return isFocusedForTyping && onCopyText != nil
    }
    return isInputEnabled && window?.isKeyWindow == true
  }

  private func edit(_ letter: String) {
    guard canType(), let code = KeyMap.controlShortcuts[letter] else { return }
    let held = modifiersDown
    setModifiers([KeyMap.leftControl])
    tap(code)
    setModifiers(held)
  }

  // MARK: - Focus

  public override var acceptsFirstResponder: Bool { true }

  /// Android sends keys to the display touched last, so the click that
  /// activates a window has to reach the guest too.
  public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// Takes events that land on the view that draws the display.
  public override func hitTest(_ point: NSPoint) -> NSView? {
    super.hitTest(point) == nil ? nil : self
  }

  public override func resignFirstResponder() -> Bool {
    releaseInput()
    return super.resignFirstResponder()
  }

  public override func viewWillMove(toWindow newWindow: NSWindow?) {
    releaseInput()
    super.viewWillMove(toWindow: newWindow)
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NotificationCenter.default
    center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
    center.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
    guard let window else { return }
    center.addObserver(
      self, selector: #selector(menuOpened(_:)),
      name: NSMenu.didBeginTrackingNotification, object: nil)
    center.addObserver(
      self, selector: #selector(windowResignedKey(_:)),
      name: NSWindow.didResignKeyNotification, object: window)
  }

  @objc private func menuOpened(_ note: Notification) { releaseHeldInput() }
  @objc private func windowResignedKey(_ note: Notification) { releaseInput() }

  // MARK: - Keyboard

  public override func keyDown(with event: NSEvent) {
    guard canType() else { return }
    syncModifiers(with: event)
    guard !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
    if let binding = bindingsByKey[event.keyCode] {
      if isFocusedForTyping && !event.isARepeat && !videoRect.isEmpty { pressTouch(binding) }
      return
    }
    guard let code = KeyMap.code(for: event.keyCode) else { return super.keyDown(with: event) }
    if event.modifierFlags.contains(.option), KeyMap.wordEditing.contains(code) {
      // In Android text fields Alt-Backspace deletes the entire line.
      let held = modifiersDown
      setModifiers(held.subtracting([KeyMap.leftOption, 100]).union([KeyMap.leftControl]))
      tap(code)
      setModifiers(held)
      return
    }
    // Android repeats held keys itself.
    if keysDown.insert(code).inserted { send(code, isDown: true) }
  }

  public override func keyUp(with event: NSEvent) {
    liftKeyTouches { $0.keyCode == event.keyCode }
    guard let code = KeyMap.code(for: event.keyCode), keysDown.remove(code) != nil else { return }
    send(code, isDown: false)
  }

  public override func flagsChanged(with event: NSEvent) {
    guard isInputEnabled, clickedContent, window?.isKeyWindow == true else { return }
    syncModifiers(with: event)
  }

  public override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.type == .keyDown, event.modifierFlags.contains(.command),
      window?.firstResponder === self, let shortcut = KeyMap.shortcut(for: event)
    else { return super.performKeyEquivalent(with: event) }
    guard canType() else { return true }
    syncModifiers(with: event)
    // Pressed and released at once: AppKit sends no key up while Command is held.
    if let modifier = shortcut.modifier { send(modifier, isDown: true) }
    tap(shortcut.code)
    if let modifier = shortcut.modifier { send(modifier, isDown: false) }
    return true
  }

  /// Every key event carries the full modifier state, which corrects changes
  /// made while another window had the keyboard.
  private func syncModifiers(with event: NSEvent) {
    // Navigation keys set the Function flag themselves, even without Fn. Only
    // an event from the Fn key shows that it was released.
    if event.type == .flagsChanged, event.keyCode == KeyMap.macFunctionKey,
      !event.modifierFlags.contains(.function)
    {
      // A remapped key may be released with a different key code after Fn.
      for code in keysDown.intersection(KeyMap.functionRemaps) {
        keysDown.remove(code)
        send(code, isDown: false)
      }
      liftKeyTouches { touch in
        guard let code = KeyMap.code(for: touch.keyCode) else { return false }
        return KeyMap.functionRemaps.contains(code)
      }
    }
    // The key up of a key still held now would never arrive.
    if event.modifierFlags.contains(.command) {
      releaseKeys()
      liftKeyTouches()
    }
    setModifiers(KeyMap.modifiers(in: event.modifierFlags))
    setCapsLock(event.modifierFlags.contains(.capsLock))
  }

  private func setModifiers(_ wanted: Set<UInt16>) {
    for code in modifiersDown.subtracting(wanted) { send(code, isDown: false) }
    for code in wanted.subtracting(modifiersDown) { send(code, isDown: true) }
    modifiersDown = wanted
  }

  /// Off whenever this view lacks the keyboard, so that views sharing a guest
  /// agree on where its Caps Lock starts.
  private func setCapsLock(_ isOn: Bool) {
    guard isOn != isCapsLockOn else { return }
    isCapsLockOn = isOn
    tap(KeyMap.capsLock)
  }

  private func releaseKeys() {
    for code in keysDown { send(code, isDown: false) }
    keysDown = []
  }

  private func tap(_ code: UInt16) {
    send(code, isDown: true)
    send(code, isDown: false)
  }

  private func send(_ code: UInt16, isDown: Bool) {
    control.post(.key(code: code, isDown: isDown))
  }

  // MARK: - Touches

  private struct KeyTouch {
    let keyCode: UInt16
    let contact: TouchContact
    let canCheckRelease: Bool
  }

  /// The engine tracks ten contacts per display. A new press never displaces
  /// an existing finger, even when the last slot belongs to the pointer.
  private var canStartTouch: Bool {
    keyTouches.count + (pointerTouch == nil ? 0 : 1) < 10
  }

  private func postTouches() {
    var contacts = keyTouches.map(\.contact)
    if let pointerTouch { contacts.append(pointerTouch) }
    control.post(.touch(display: display, contacts: contacts))
  }

  private func pressTouch(_ binding: TouchBinding) {
    let key = binding.keyCode
    // A fresh press after a missed key up must start a new gesture.
    liftKeyTouches { $0.keyCode == key }
    guard canStartTouch else { return }
    // ID 1 belongs to the mouse or scroll finger.
    let contact = TouchContact(id: UInt32(key) + 2, x: binding.x, y: binding.y)
    let isDown = CGEventSource.keyState(.combinedSessionState, key: key)
    keyTouches.append(KeyTouch(keyCode: key, contact: contact, canCheckRelease: isDown))
    postTouches()

    // AppKit can consume a key up during event tracking. Check only keys
    // reported down at the original press, so synthetic presses still work.
    guard isDown, releaseCheck == nil else { return }
    releaseCheck = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled, let self else { return }
        guard self.isFocusedForTyping else {
          self.releaseInput()
          return
        }
        self.liftKeyTouches { touch in
          touch.canCheckRelease
            && !CGEventSource.keyState(.combinedSessionState, key: touch.keyCode)
        }
      }
    }
  }

  private func liftKeyTouches(where shouldLift: (KeyTouch) -> Bool = { _ in true }) {
    let count = keyTouches.count
    keyTouches.removeAll(where: shouldLift)
    guard keyTouches.count != count else { return }
    if !keyTouches.contains(where: \.canCheckRelease) {
      releaseCheck?.cancel()
      releaseCheck = nil
    }
    postTouches()
  }

  private func liftAllTouches() {
    let hadPointer = pointerTouch != nil
    pointerTouch = nil
    resetScroll()
    if !keyTouches.isEmpty {
      liftKeyTouches()
    } else if hadPointer {
      postTouches()
    }
  }

  // MARK: - Mouse

  public override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    guard isInputEnabled, window?.isKeyWindow == true, videoRect.contains(point) else { return }
    liftPointer()
    syncModifiers(with: event)
    guard canStartTouch else { return }
    clickedContent = true
    touch(point)
    gamepad.setActive(true)
    onContentClick?()
  }

  public override func mouseDragged(with event: NSEvent) {
    if isMouseDown { touch(convert(event.locationInWindow, from: nil)) }
  }

  public override func mouseUp(with event: NSEvent) {
    guard isMouseDown else { return }
    touch(convert(event.locationInWindow, from: nil))
    liftPointer()
  }

  public override func rightMouseDown(with event: NSEvent) {
    guard videoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
    sendBack()
  }

  /// Where the display appears: aspect fitted and centered.
  private var videoRect: CGRect {
    guard sourceSize.width > 0, sourceSize.height > 0 else { return .zero }
    let scale = min(bounds.width / sourceSize.width, bounds.height / sourceSize.height)
    let size = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
    return CGRect(
      x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
      width: size.width, height: size.height)
  }

  /// Puts the finger at a point in view coordinates, or moves it there. The
  /// engine command moves points outside the display to its nearest edge.
  private func touch(_ point: CGPoint) {
    let video = videoRect
    guard !video.isEmpty else { return }
    pointerTouch = TouchContact(
      id: 1, x: (point.x - video.minX) / video.width, y: (video.maxY - point.y) / video.height)
    postTouches()
  }

  private func resetScroll() {
    wheelEnd?.cancel()
    wheelEnd = nil
    scrollTravel = .zero
    isScrolling = false
  }

  private func liftPointer() {
    resetScroll()
    guard pointerTouch != nil else { return }
    pointerTouch = nil
    postTouches()
  }

  // MARK: - Scrolling

  /// AppKit leaves the line height of a mouse wheel to the view.
  private static let pointsPerWheelLine: CGFloat = 40
  /// Long enough without movement that Android does not fling the content.
  private static let wheelRest = Duration.milliseconds(100)

  /// Drags a finger from the pointer. Android adds its own fling when the
  /// finger lifts, so the momentum events of macOS are not used.
  public override func scrollWheel(with event: NSEvent) {
    // A touch in another window would move Android's keyboard focus there.
    guard isInputEnabled, window?.isKeyWindow == true, !isMouseDown, event.momentumPhase.isEmpty
    else { return }
    let isWheel = event.phase.isEmpty
    if event.phase.contains(.began) { liftPointer() }

    let unit = event.hasPreciseScrollingDeltas ? 1 : Self.pointsPerWheelLine
    let delta = CGVector(dx: event.scrollingDeltaX * unit, dy: -event.scrollingDeltaY * unit)
    if delta != .zero {
      scroll(by: delta, at: convert(event.locationInWindow, from: nil), isWheel: isWheel)
    }

    if isWheel {
      wheelEnd?.cancel()
      wheelEnd = Task { [weak self] in
        try? await Task.sleep(for: Self.wheelRest)
        if !Task.isCancelled { self?.liftPointer() }
      }
    } else if !event.phase.isDisjoint(with: [.ended, .cancelled]) {
      liftPointer()
    }
  }

  private func scroll(by delta: CGVector, at pointer: CGPoint, isWheel: Bool) {
    let video = videoRect
    if isScrolling, let contact = pointerTouch {
      // The picture may have moved or scaled since the last delta.
      let finger = CGPoint(
        x: video.minX + contact.x * video.width, y: video.maxY - contact.y * video.height)
      let next = CGPoint(x: finger.x + delta.dx, y: finger.y + delta.dy)
      if video.contains(next) {
        return touch(next)
      }
      // Out of room, so start another stroke.
      liftPointer()
    }
    guard canStartTouch, video.contains(pointer) else { return }

    // Android takes a finger that moves less than 8 dp for a tap. That is 2.2%
    // of the width of a 360 dp phone, so a stroke starts with at least 3%.
    let slop = min(video.width, video.height) * 0.03
    scrollTravel.dx += delta.dx
    scrollTravel.dy += delta.dy
    if isWheel {
      // One notch may be shorter than that, and must still scroll.
      if abs(scrollTravel.dx) > abs(scrollTravel.dy) {
        scrollTravel.dx += scrollTravel.dx < 0 ? -slop : slop
      } else {
        scrollTravel.dy += scrollTravel.dy < 0 ? -slop : slop
      }
    }
    guard hypot(scrollTravel.dx, scrollTravel.dy) >= slop else { return }

    // Away from the edges there is room to move, and no system gesture starts.
    let area = video.insetBy(dx: slop * 4, dy: slop * 4)
    let start = CGPoint(
      x: min(max(pointer.x, area.minX), area.maxX), y: min(max(pointer.y, area.minY), area.maxY))
    let next = CGPoint(
      x: min(max(start.x + scrollTravel.dx, video.minX), video.maxX),
      y: min(max(start.y + scrollTravel.dy, video.minY), video.maxY))
    scrollTravel = .zero
    isScrolling = true
    touch(start)
    touch(next)
  }
}
