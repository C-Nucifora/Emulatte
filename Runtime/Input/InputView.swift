import AppKit
import Carbon.HIToolbox
import EngineClient

@MainActor
public protocol InputAccessibility: AnyObject {
  var roots: [NSAccessibilityElement] { get }
  var truncated: Bool { get }
  var focusedElement: NSAccessibilityElement? { get }
  func hitTest(_ point: NSPoint) -> NSAccessibilityElement?
  func inputFocusLost()
  func pictureChanged()
}

/// Sends the keyboard, mouse and trackpad input of one window to one guest
/// display.
///
/// Put the view that draws the display inside this one, filling its bounds, and
/// make this view the window's first responder. It handles only events that
/// AppKit delivers to its own window.
///
/// Keys and touches are released when the window stops being key, when the view
/// stops being first responder and when it leaves its window.
///
/// While an Android editor has input on this display, the view is also a text input client.
/// Typing then goes through macOS's text input system to Android's input method, so the Mac's
/// keyboard layout, dead keys, input methods, emoji picker and dictation all work. Set
/// `textInput` to turn that on. Without it, or without an editor, every key is a raw key.
@MainActor
public final class InputView: NSView, NSMenuItemValidation {
  /// A paused guest buffers input, including key presses. Do not enqueue it.
  public var isInputEnabled = true {
    didSet {
      if oldValue && !isInputEnabled { releaseInput() }
      updateSecureInput()
    }
  }

  /// Asked before the pointer's finger goes down. The game controls answer false
  /// while they hold all ten contacts.
  public var reservePointerContact: () -> Bool = { true }
  /// Called after the pointer's finger lifts.
  public var releasePointerContact: () -> Void = {}
  /// Mac key codes whose press the game took, until their release.
  package var gameKeys: () -> Set<UInt16> = { [] }
  /// Gets each controller report first. True keeps it from Android, which then
  /// sees a controller at rest.
  public var onGamepadReport: ((GamepadReport) -> Bool)? {
    didSet { gamepad.redirect = onGamepadReport }
  }

  package func resetGamepad(mappedTriggerRelease: Double?) {
    gamepad.reset(mappedTriggerRelease: mappedTriggerRelease)
  }

  /// A click inside the retained picture while the new layout is pending.
  package var onClickWithoutLayout: (() -> Void)?
  public var onKeyboardFocusNeeded: (() -> Void)?
  /// The two ends of an accepted primary click in display coordinates.
  /// Use event times, since a text commit can delay delivery to Android.
  package var onPointerDown: ((TouchContact, TimeInterval) -> Void)?
  package var onPointerUp: ((TouchContact, TimeInterval) -> Void)?
  public var onContentClick: (() -> Void)?
  public var onFocusLost: (() -> Void)?
  public enum ClipboardDestination { case mac, android }
  public var onCopyText: ((ClipboardDestination) -> Void)?
  var clickedContent = false {
    didSet {
      if clickedContent {
        typing.clickedContent()
        // A late answer to an earlier AX press must not redirect this click.
        guestAccessibility?.inputFocusLost()
      }
    }
  }
  /// The view that a person was typing in when its window stopped being key, until the app or
  /// another Android window takes over. Opening the emoji picker may take key status from the
  /// window, and what is picked then still belongs here. Android's own focus has not moved.
  private static weak var lender: InputView?
  /// The emoji picker, dictation and input methods may put text into the Android editor. They
  /// reach the view without a key press, so `canType` does not stop them.
  private var acceptsText: Bool { isInputEnabled && (hasTypingFocus || Self.lender === self) }
  private var hasTypingFocus: Bool {
    clickedContent
      || (typing.hasAccessibilityTyping && isAccessibilityInputTarget
        && (!typing.typesPassword || secureInput.isOn))
  }

  /// A cursor movement, an action reply and a delayed announcement must
  /// never take the keyboard away from the current responder.
  package var isAccessibilityInputTarget: Bool {
    guard guestAccessibility != nil, isInputEnabled, let window, window.attachedSheet == nil,
      window.firstResponder === self, !window.isMiniaturized
    else { return false }
    let focus = keyboardFocus
    return focus.isKeyWindow && focus.isAppActive
  }

  public weak var guestAccessibility: (any InputAccessibility)?

  public override func isAccessibilityElement() -> Bool {
    guestAccessibility != nil || super.isAccessibilityElement()
  }

  public override func accessibilityRole() -> NSAccessibility.Role? {
    guestAccessibility == nil ? super.accessibilityRole() : .group
  }

  public override func accessibilityRoleDescription() -> String? {
    // The only root may have fallen beyond the snapshot limit. In that
    // case the host is the only reachable element that can carry the warning.
    guard let tree = guestAccessibility, tree.truncated, tree.roots.isEmpty else {
      return super.accessibilityRoleDescription()
    }
    let role = NSAccessibility.Role.group.description(with: nil)
    return role.map { "incomplete " + $0 } ?? "incomplete"
  }

  public override func accessibilityChildren() -> [Any]? {
    guard let roots = guestAccessibility?.roots, !roots.isEmpty else {
      return super.accessibilityChildren()
    }
    // The window's own status message is a subview.
    return roots + (super.accessibilityChildren() ?? [])
  }

  private var saidHowToType = false

  /// VoiceOver does not read the message that appears over the video. Once per visit is enough.
  private func sayHowToType() {
    guard isAccessibilityInputTarget, !saidHowToType, let window else { return }
    saidHowToType = true
    NSAccessibility.post(
      element: window, notification: .announcementRequested,
      userInfo: [
        .announcement: "Click in this window or activate a text field to type.",
        .priority: NSAccessibilityPriorityLevel.high.rawValue,
      ])
  }

  // These NSObject callbacks lack main actor annotations. The result is
  // unwrapped on the same thread, without sending the element to another task.
  private struct AccessibilityResult: @unchecked Sendable {
    let element: NSAccessibilityElement?
  }

  public override func accessibilityHitTest(_ point: NSPoint) -> Any? {
    guard Thread.isMainThread else { return super.accessibilityHitTest(point) }
    let result = MainActor.assumeIsolated {
      AccessibilityResult(element: guestAccessibility?.hitTest(point))
    }
    return result.element ?? super.accessibilityHitTest(point)
  }

  public override var accessibilityFocusedUIElement: Any? {
    guard Thread.isMainThread else { return super.accessibilityFocusedUIElement }
    let result = MainActor.assumeIsolated {
      AccessibilityResult(
        element: isAccessibilityInputTarget ? guestAccessibility?.focusedElement : nil)
    }
    return result.element ?? super.accessibilityFocusedUIElement
  }

  /// A click in the previous editor cannot authorize typing while a press
  /// moves Android's keyboard. The new field might be a password.
  package func willPressAccessibilityField() {
    if Self.lender === self { Self.lender = nil }
    guard clickedContent else { return }
    clickedContent = false
    gamepad.setActive(false)
    typing.discardPendingInput()
    releaseTyping()
    // The field press is still pending. Only the game controls can lift their own fingers.
    onFocusLost?()
  }

  package func setAccessibilityTyping(display: Int, password: Bool?) {
    guard let password, isAccessibilityInputTarget else {
      typing.cancelAccessibilityTyping()
      return
    }
    typing.activateAccessibilityField(display: display, password: password)
  }

  /// The guest's text session for this display, or nil to send raw keys only.
  public var textInput: (any TextInputChannel)? {
    get { typing.channel }
    set { typing.channel = newValue }
  }
  let typing = TextTyping()

  /// An Android editor has input on this display, or the Mac's input method has text open.
  /// Keys belong to typing then. Whatever maps keys to something else, such as game
  /// controls, should let them pass while this holds.
  public var isTypingText: Bool {
    typing.hasEditor || typing.isComposing || typing.takesRawPassword
  }

  /// The Mac's input method has text open. Every key is then its own: Space picks a
  /// candidate and Esc cancels. Game controls need this apart from `isTypingText`, because
  /// without a composition Esc first frees a pointer that mouse-look holds.
  public var isComposingText: Bool { typing.isComposing }

  /// Types a password with the keyboard layout alone. See `LayoutKeys`.
  var passwordKeys = LayoutKeys()
  /// The layout that types passwords, or nil for the one in use. Tests set it.
  var passwordLayout: LayoutKeys.Layout?
  /// Keeps other Mac processes from watching the keys of a password. See `SecureInput`.
  var secureInput = SecureInput()
  /// Whether this view's window is key in the active app. Tests replace it.
  var hasKeyboardFocus: (() -> (isKeyWindow: Bool, isAppActive: Bool))?
  private var isResponder = false
  /// Where panels go when the Android editor cannot say where its caret is.
  private var lastClick: CGPoint?

  public var isFocusedForTyping: Bool {
    isInputEnabled && hasTypingFocus && window?.isKeyWindow == true
      && window?.firstResponder === self
  }

  /// The engine has one keyboard. Making a Mac window key does not select
  /// Android's focused display. Require a click, a finger of the game controls or
  /// an explicit field activation on each switch. A remembered editor is not enough.
  private func canType() -> Bool {
    guard isInputEnabled, window?.isKeyWindow == true else { return false }
    guard hasTypingFocus else {
      onKeyboardFocusNeeded?()
      sayHowToType()
      return false
    }
    return true
  }

  /// The display's size in pixels. Touches are ignored until this is set.
  public var sourceSize = CGSize.zero {
    didSet {
      // The same position now means another place in the guest.
      if sourceSize != oldValue { cancelPointerInput() }
    }
  }

  /// The size in pixels of the picture on screen, or zero when there is none. It outlasts
  /// `sourceSize`, which is zero while touches wait for the next frame, as in a covered
  /// window that kept its last picture. Accessibility places Android's elements by it.
  public var pictureSize = CGSize.zero {
    didSet {
      if pictureSize != oldValue { guestAccessibility?.pictureChanged() }
    }
  }
  /// Where that picture appears in the view: aspect fitted and centered.
  public var pictureRect: CGRect { TouchMapping(source: pictureSize, bounds: bounds).video }

  private let display: Int
  private let control: EngineControl
  private let gamepad: GamepadInput

  private var keysDown: Set<UInt16> = []
  /// Option word edits are taps. Only repeat one that began in this view.
  private var wordKeysDown: Set<UInt16> = []
  /// AppKit may withhold key up until Command is released.
  private var shortcutKey: UInt16?
  private var modifiersDown: Set<UInt16> = []
  private var isCapsLockOn = false

  /// The fingers the game controls hold down. They use contact IDs 2 to 11.
  private var gameContacts: [TouchContact] = []
  private var pointerTouch: TouchContact?
  /// The mouse button is down. The finger may still wait for the text typed before the click.
  private var isMouseDown = false
  private var isScrolling = false
  /// Scrolling not yet sent because no finger is down.
  private var scrollTravel = CGVector.zero
  private var wheelEnd: Task<Void, Never>?

  public init(frame: NSRect, display: Int, control: EngineControl) {
    self.display = display
    self.control = control
    self.gamepad = GamepadInput(control: control)
    super.init(frame: frame)
    typing.postKey = { [control] key in control.post(.key(code: key.code, isDown: key.isDown)) }
    typing.postTouch = { [weak self] in self?.click($0) }
    typing.discardMarkedText = { [weak self] in self?.textContext?.discardMarkedText() }
    typing.caretChanged = { [weak self] in self?.textContext?.invalidateCharacterCoordinates() }
    typing.editorPresenceChanged = { [weak self] in
      // AppKit asks for the input context again, which is how the input method learns that
      // typing here started or stopped.
      if let self, self.window?.firstResponder === self { NSApp.updateWindows() }
    }
    typing.editorDidChange = { [weak self] in
      self?.passwordKeys.reset()
      self?.updateSecureInput()
    }
    typing.accessibilityTypingChanged = { [weak self] enabled in
      guard let self else { return }
      if enabled {
        guard self.hasTypingFocus else { return self.typing.cancelAccessibilityTyping() }
        self.onContentClick?()
      } else {
        self.releaseTyping()
      }
    }
  }

  private var keyboardFocus: (isKeyWindow: Bool, isAppActive: Bool) {
    hasKeyboardFocus?() ?? (window?.isKeyWindow == true, window != nil && NSApp?.isActive == true)
  }

  /// Secure event input is on exactly while a password can be typed here. Every way out of
  /// that state ends here: another editor or none, a lost session, a pause, the view or the
  /// window losing the keyboard, the app going to the background, the window closing.
  private func updateSecureInput() {
    let focus = keyboardFocus
    secureInput.update(
      SecureInput.Facts(
        isPasswordEditor: typing.typesPassword || typing.takesRawPassword,
        isInputEnabled: isInputEnabled, isFirstResponder: isResponder,
        isKeyWindow: focus.isKeyWindow, isAppActive: focus.isAppActive))
  }

  @available(*, unavailable)
  public required init?(coder: NSCoder) {
    fatalError("InputView needs a display and an engine connection")
  }

  /// This port may now belong to a different Android display.
  package func displayDisconnected() {
    typing.discardPendingInput()
    releaseInput()
  }

  /// Releases every key and touch this view holds down in the guest. Text that the Mac's
  /// input method has open stays in the Android editor as it is.
  public func releaseInput() {
    clickedContent = false
    guestAccessibility?.inputFocusLost()
    typing.cancelAccessibilityTyping()
    if Self.lender === self { Self.lender = nil }
    saidHowToType = false
    gamepad.setActive(false)
    typing.focusLost()
    releaseTyping()
    updateSecureInput()
    onFocusLost?()
  }

  private func releaseTyping() {
    passwordKeys.reset()
    releaseHeldInput()
  }

  private func releaseHeldInput() {
    shortcutKey = nil
    releaseKeys(includingTextKeys: true)
    setModifiers([])
    setCapsLock(false)
    // The releases above must not wait behind text that Android may never acknowledge.
    typing.releaseKeys()
    cancelPointerInput()
  }

  /// Presses and releases Android's back key.
  public func sendBack() {
    guard canType() else { return }
    inOrder { view in
      view.typing.interrupt()
      view.setModifiers([])
      view.tap(KeyMap.back)
    }
  }

  /// Does something now, or after the presses that wait to hear which editor has input.
  private func inOrder(_ action: @escaping (InputView) -> Void) {
    let isHeld = typing.hold(waits: false) { [weak self] in
      if let self, self.isInputEnabled { action(self) }
    }
    if !isHeld { action(self) }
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
    inOrder { view in
      view.typing.interrupt()
      let held = view.modifiersDown
      view.setModifiers([KeyMap.leftControl])
      view.tap(code)
      view.setModifiers(held)
    }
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

  public override func becomeFirstResponder() -> Bool {
    isResponder = super.becomeFirstResponder()
    updateSecureInput()
    return isResponder
  }

  public override func resignFirstResponder() -> Bool {
    releaseInput()
    guard super.resignFirstResponder() else { return false }
    isResponder = false
    updateSecureInput()
    return true
  }

  public override func viewWillMove(toWindow newWindow: NSWindow?) {
    releaseInput()
    // A view on its way to another window, or to none, is not first responder there.
    isResponder = false
    updateSecureInput()
    super.viewWillMove(toWindow: newWindow)
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NotificationCenter.default
    center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
    center.removeObserver(self, name: NSWindow.willBeginSheetNotification, object: nil)
    center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
    center.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
    center.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
    center.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: nil)
    updateSecureInput()
    guard let window else { return }
    center.addObserver(
      self, selector: #selector(keyboardFocusChanged(_:)),
      name: NSWindow.didBecomeKeyNotification, object: window)
    center.addObserver(
      self, selector: #selector(keyboardFocusChanged(_:)),
      name: NSApplication.didResignActiveNotification, object: nil)
    center.addObserver(
      self, selector: #selector(keyboardFocusChanged(_:)),
      name: NSApplication.didBecomeActiveNotification, object: nil)
    center.addObserver(
      self, selector: #selector(menuOpened(_:)),
      name: NSMenu.didBeginTrackingNotification, object: nil)
    center.addObserver(
      self, selector: #selector(windowResignedKey(_:)),
      name: NSWindow.didResignKeyNotification, object: window)
    center.addObserver(
      self, selector: #selector(sheetWillOpen(_:)),
      name: NSWindow.willBeginSheetNotification, object: window)
  }

  @objc private func sheetWillOpen(_ note: Notification) { releaseInput() }
  @objc private func menuOpened(_ note: Notification) {
    typing.releaseHeld()
    releaseHeldInput()
  }
  /// The two notifications that take the keyboard away settle secure event input themselves,
  /// whatever the window and the app still say. Nothing else might come to correct it.
  @objc private func windowResignedKey(_ note: Notification) {
    let wasTyping = clickedContent
    releaseInput()
    if wasTyping { Self.lender = self }
    secureInput.set(false)
  }
  @objc private func keyboardFocusChanged(_ note: Notification) {
    updateSecureInput()
    if note.name == NSApplication.didResignActiveNotification {
      releaseInput()
      secureInput.set(false)
      Self.lender = nil
    } else if note.name == NSWindow.didBecomeKeyNotification, Self.lender !== self {
      Self.lender = nil
    }
  }

  // MARK: - Keyboard

  public override func keyDown(with event: NSEvent) {
    guard canType() else { return }
    // The game may have released a modifier by the time the editor answers.
    let taken = gameKeys()
    guard let event = KeyMap.keyPress(event, excluding: taken) else { return }
    inOrder { $0.syncModifiers(with: event, excluding: taken) }
    guard !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
    if typeText(with: event) { return }
    if !sendKey(with: event) { super.keyDown(with: event) }
  }

  /// A press that waited to hear which editor has input.
  private func replay(_ event: NSEvent) {
    guard isInputEnabled else { return }
    // KeyMap.keyPress already removed the game's modifiers at arrival.
    syncModifiers(with: event, excluding: [])
    if !typeText(with: event) { _ = sendKey(with: event) }
  }

  /// Sends a press to the engine. Returns false for a key that Android does not have.
  func sendKey(with event: NSEvent) -> Bool {
    guard let code = KeyMap.code(for: event.keyCode) else { return false }
    let wordEdit = event.modifierFlags.contains(.option) && KeyMap.wordEditing.contains(code)
    // Android repeats held keys itself. A repeat can also arrive here after
    // the original press went to another window or the text system.
    if event.isARepeat && !wordKeysDown.contains(code) && !(wordEdit && keysDown.contains(code)) {
      return true
    }
    typing.interrupt()
    if wordEdit {
      // In Android text fields Alt-Backspace deletes the entire line.
      if keysDown.remove(code) != nil { send(code, isDown: false) }
      wordKeysDown.insert(code)
      let held = modifiersDown
      setModifiers(held.subtracting([KeyMap.leftOption, 100]).union([KeyMap.leftControl]))
      tap(code)
      setModifiers(held)
      return true
    }
    // Releasing Option while still holding the arrow resumes ordinary movement.
    wordKeysDown.remove(code)
    if keysDown.insert(code).inserted { send(code, isDown: true) }
    return true
  }

  private func keyState(for keyCode: UInt16) -> TextKeyRouter.State {
    TextKeyRouter.State(
      hasEditor: typing.hasEditor, isComposing: typing.isComposing,
      isHeldAsKey: KeyMap.code(for: keyCode).map(keysDown.contains) ?? false,
      isHeldAsText: typing.textKeys.contains(keyCode))
  }

  /// Offers a key press to macOS's text input system if an Android editor has input. Returns
  /// false if Android should get the press as a key: there is no editor, the press is a
  /// shortcut, or the text system handed it back as a command such as an arrow or Return.
  ///
  /// Right after something that can move input, the press waits here until the guest says which
  /// editor has it. The input method would otherwise see the first letters of a password.
  func typeText(with event: NSEvent) -> Bool {
    let press = TextKeyRouter.Press(
      keyCode: event.keyCode, modifiers: event.modifierFlags, isRepeat: event.isARepeat)
    let route = TextKeyRouter.route(press, keyState(for: press.keyCode))
    let typesNothing = TextKeyRouter.typesNothing(press)
    // Any other press ends Android's repeat of a held key. A letter reaches Android as text, so
    // a Backspace still held would go on and delete it. Touches are not keys and stay down.
    if route == .text && !typesNothing && !event.isARepeat { releaseKeys() }
    // A queued Return can move to the next field before its first repeat.
    // By then the original press may have become a text key.
    let waitsForEditor = { [weak self] in
      guard let self, !typesNothing else { return false }
      return TextKeyRouter.route(press, self.keyState(for: press.keyCode)) == .text
    }
    if typing.hold(checking: waitsForEditor, { [weak self] in self?.replay(event) }) {
      return true
    }
    guard route == .text, !(typing.isUnsure && typesNothing) else { return false }
    if typing.typesPassword { return typePassword(with: event) }
    typing.press = TextTyping.Press(modifiers: event.modifierFlags)
    // Calls insertText, setMarkedText or doCommand below. It calls none of them when the
    // input method keeps the key for itself, and then Android must not see the key either.
    interpretKeyEvents([event])
    let wantsKey = typing.press?.wantsKey ?? false
    typing.press = nil
    if wantsKey { return false }
    typing.textKeys.insert(event.keyCode)
    return true
  }

  /// Types a key press into an Android password field. The Mac's keyboard layout decides
  /// what it types, and nothing else on the Mac takes part: no input method, no dictation
  /// and no picker. Returns false for a press that types nothing, which is then a raw key.
  private func typePassword(with event: NSEvent) -> Bool {
    let typed = passwordKeys.type(
      keyCode: event.keyCode, modifiers: event.modifierFlags,
      layout: passwordLayout ?? .current)
    switch typed {
    case .text(let text):
      typing.type(text)
    case .pending:
      break
    case .none:
      // Return does what the editor says, as it does through the text system.
      // Without knowing the editor it is a key.
      guard [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)), !typing.isBlind
      else { return false }
      typing.press = TextTyping.Press(modifiers: event.modifierFlags)
      typing.command(#selector(NSResponder.insertNewline(_:)))
      let wantsKey = typing.press?.wantsKey ?? false
      typing.press = nil
      if wantsKey { return false }
    }
    typing.textKeys.insert(event.keyCode)
    return true
  }

  public override func keyUp(with event: NSEvent) {
    let flags = KeyMap.inputFlags(event.modifierFlags, excluding: gameKeys())
    inOrder { $0.releaseKey(event.keyCode, flags: flags) }
  }

  private func releaseKey(_ keyCode: UInt16, flags: NSEvent.ModifierFlags) {
    if shortcutKey == keyCode || !flags.contains(.command) { shortcutKey = nil }
    typing.textKeys.remove(keyCode)
    if let code = KeyMap.code(for: keyCode) {
      wordKeysDown.remove(code)
      if keysDown.remove(code) != nil { send(code, isDown: false) }
    }
    releaseMissingModifiers(flags)
  }

  // A key up or a system shortcut can reveal a missed modifier release
  // without owning any new modifiers.
  private func releaseMissingModifiers(_ flags: NSEvent.ModifierFlags) {
    let stillDown = KeyMap.modifiers(in: flags, bothIfUnspecified: true)
    setModifiers(modifiersDown.intersection(stillDown))
    if !flags.contains(.capsLock) { setCapsLock(false) }
  }

  public override func flagsChanged(with event: NSEvent) {
    guard isInputEnabled, hasTypingFocus, window?.isKeyWindow == true else { return }
    let taken = gameKeys()
    inOrder { $0.syncModifiers(with: event, excluding: taken) }
  }

  public override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.type == .keyDown, event.modifierFlags.contains(.command),
      window?.isKeyWindow == true, window?.firstResponder === self
    else { return super.performKeyEquivalent(with: event) }
    let shortcut = KeyMap.shortcut(for: event)
    if shortcut != nil, !canType() { return true }
    let taken = gameKeys()
    inOrder { view in
      guard let shortcut, !event.isARepeat || view.shortcutKey == event.keyCode else {
        // Command can swallow key ups even when AppKit takes the shortcut.
        if !event.isARepeat { view.shortcutKey = nil }
        view.releaseKeys(includingTextKeys: true)
        view.releaseMissingModifiers(KeyMap.inputFlags(event.modifierFlags, excluding: taken))
        return
      }
      view.shortcutKey = event.keyCode
      view.typing.interrupt()
      view.syncModifiers(with: event, excluding: taken)
      // Pressed and released at once: AppKit sends no key up while Command is held.
      if let modifier = shortcut.modifier { view.send(modifier, isDown: true) }
      view.tap(shortcut.code)
      if let modifier = shortcut.modifier { view.send(modifier, isDown: false) }
    }
    return shortcut != nil || super.performKeyEquivalent(with: event)
  }

  /// Every key event carries the full modifier state, which corrects changes
  /// made while another window had the keyboard.
  private func syncModifiers(with event: NSEvent, excluding taken: Set<UInt16>) {
    // Pressing or releasing Fn can change the code of the eventual key up.
    // Navigation keys set the Function flag themselves, so check the physical key.
    if event.type == .flagsChanged, event.keyCode == KeyMap.macFunctionKey {
      let affected = event.modifierFlags.contains(.function)
        ? KeyMap.functionSources : KeyMap.functionRemaps
      wordKeysDown.subtract(affected)
      for code in keysDown.intersection(affected) {
        keysDown.remove(code)
        send(code, isDown: false)
      }
    }
    // The key up of a key still held now would never arrive.
    if event.modifierFlags.contains(.command) {
      releaseKeys(includingTextKeys: event.type == .keyDown || event.type == .flagsChanged)
    } else {
      shortcutKey = nil
    }
    // A repeat from another window must not start a modifier here.
    if event.type == .keyDown, event.isARepeat, shortcutKey != event.keyCode,
      !typing.textKeys.contains(event.keyCode)
    {
      guard let code = KeyMap.code(for: event.keyCode),
        keysDown.contains(code) || wordKeysDown.contains(code)
      else { return }
    }
    let flags = KeyMap.inputFlags(event.modifierFlags, excluding: taken)
    setModifiers(KeyMap.modifiers(in: flags))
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

  private func releaseKeys(includingTextKeys: Bool = false) {
    if includingTextKeys { typing.textKeys = [] }
    for code in keysDown { send(code, isDown: false) }
    keysDown = []
    wordKeysDown = []
  }

  private func tap(_ code: UInt16) {
    send(code, isDown: true)
    send(code, isDown: false)
  }

  /// Goes out after any text that Android has yet to deal with. See `KeyGate`.
  private func send(_ code: UInt16, isDown: Bool) {
    typing.post(KeyGate.Key(code: code, isDown: isDown))
  }

  // MARK: - Touches

  /// The engine tracks ten contacts per display. The pointer never displaces a
  /// finger of the game controls.
  private var canStartTouch: Bool {
    gameContacts.count + (pointerTouch == nil ? 0 : 1) < 10
  }

  /// The engine replaces the whole set each time, so every command carries the
  /// game controls' fingers and the pointer's.
  private func postTouches() {
    var contacts = gameContacts
    if let pointerTouch { contacts.append(pointerTouch) }
    control.post(.touch(display: display, contacts: contacts))
  }

  /// Replaces the fingers of the game controls. Their owner lifts them when the
  /// window loses input or the display changes size.
  public func setGameContacts(_ contacts: [TouchContact]) {
    gameContacts = contacts
    postTouches()
    if !contacts.isEmpty { gameTouchedContent() }
  }

  /// A finger of the game controls moves Android's keyboard to this display, as the finger of
  /// a click does, so it counts as one. A game that has the mouse uses every click itself. Its
  /// chat box could not be typed into otherwise, and a controller would stay silent.
  private func gameTouchedContent() {
    guard !clickedContent, isInputEnabled, window?.isKeyWindow == true else { return }
    // First, because the controller may answer at once with a finger of its own.
    clickedContent = true
    gamepad.setActive(true)
    onContentClick?()
  }

  /// Cancel the current drag and any clicks waiting for Android to accept text.
  /// The game controls release their own contacts separately.
  package func cancelPointerInput() {
    isMouseDown = false
    liftPointer()
    typing.pointerLifted()
  }

  // MARK: - Mouse

  public override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    guard isInputEnabled, window?.isKeyWindow == true else { return }
    if sourceSize == .zero {
      if pictureRect.contains(point) { onClickWithoutLayout?() }
      return
    }
    guard videoRect.contains(point), let contact = mapping.contact(id: 1, at: point) else { return }
    liftPointer()
    let taken = gameKeys()
    inOrder { $0.syncModifiers(with: event, excluding: taken) }
    guard canStartTouch else { return }
    clickedContent = true
    lastClick = point
    typing.releaseHeld()
    typing.interrupt()
    isMouseDown = true
    onPointerDown?(contact, event.timestamp)
    typing.post(.down(contact))
    gamepad.setActive(true)
    onContentClick?()
  }

  public override func mouseDragged(with event: NSEvent) {
    guard isMouseDown else { return }
    let point = convert(event.locationInWindow, from: nil)
    if let contact = mapping.contact(id: 1, at: point) { typing.post(.move(contact)) }
  }

  public override func mouseUp(with event: NSEvent) {
    guard isMouseDown else { return }
    isMouseDown = false
    let point = convert(event.locationInWindow, from: nil)
    let contact = mapping.contact(id: 1, at: point)
    if let contact { typing.post(.move(contact)) }
    typing.post(.up)
    if let contact { onPointerUp?(contact, event.timestamp) }
  }

  /// A step of a click whose turn has come.
  private func click(_ step: KeyGate.Touch) {
    switch step {
    case .down(let contact):
      if isScrolling { liftPointer() }
      touch(contact)
    case .move(let contact):
      if pointerTouch != nil && !isScrolling { touch(contact) }
    case .up:
      if !isScrolling { liftPointer() }
    }
  }

  public override func rightMouseDown(with event: NSEvent) {
    guard videoRect.contains(convert(event.locationInWindow, from: nil)) else { return }
    sendBack()
  }

  private var mapping: TouchMapping { TouchMapping(source: sourceSize, bounds: bounds) }
  /// Where the display appears: aspect fitted and centered.
  public var videoRect: CGRect { mapping.video }

  /// Puts the finger at a point in view coordinates, or moves it there.
  private func touch(_ point: CGPoint) {
    if let contact = mapping.contact(id: 1, at: point) { touch(contact) }
  }

  private func touch(_ contact: TouchContact) {
    guard pointerTouch != nil || reservePointerContact() else { return }
    pointerTouch = contact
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
    releasePointerContact()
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
    // Scrolling sends touches. Let a click select the display first.
    guard isFocusedForTyping, !isMouseDown, event.momentumPhase.isEmpty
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

// MARK: - Text input

extension InputView {
  /// AppKit's own context for this view. `inputContext` hides it while no editor has input.
  fileprivate var textContext: NSTextInputContext? { super.inputContext }

  /// Without an Android editor this is nil, as it is for a Mac view that takes no text. macOS
  /// then keeps its input methods, emoji picker and dictation away, and games get plain keys.
  /// It is nil for a password field too, so that none of them sees or supplies a password.
  public override var inputContext: NSTextInputContext? {
    typing.usesTextSystem ? super.inputContext : nil
  }

  // The methods below have the names and types of PlayerCore's TextInputSessionDelegate.

  /// An editor on this display took Android's input, or started over with its text changed.
  public func textInputEditorChanged(
    display: Int, package: String, inputType: Int, imeOptions: Int, action: Int?, isPassword: Bool,
    restarted: Bool
  ) {
    typing.editorChanged(
      TextInputEditor(
        display: display, package: package, inputType: inputType, imeOptions: imeOptions,
        customAction: action, isPassword: isPassword), restarted: restarted)
  }

  /// No editor on this display has Android's input now, or the guest is not connected.
  public func textInputEditorLost() {
    typing.editorLost()
  }

  /// Android takes a password from the raw keyboard here, as its lock screen does.
  public func textInputTakesRawPassword(_ takes: Bool) {
    typing.rawPasswordChanged(takes)
  }

  /// `caret` is in pixels of the display, with y running down. Pass nil if the editor cannot say.
  public func textInputCaretMoved(to caret: CGRect?, displaySize: CGSize) {
    typing.caretMoved(to: caret.map { TextCaret(rect: $0, displaySize: displaySize) })
  }

  public func textInputApplied(through sequence: UInt64) {
    typing.applied(through: sequence)
  }

  public func textInputDisplaced(through sequence: UInt64, composing: Bool) {
    typing.displaced(through: sequence, composing: composing)
  }

  /// The Android caret in this view, or the nearest thing to it.
  fileprivate var caretRect: CGRect {
    let video = videoRect
    return typing.caret?.rect(in: video) ?? TextCaret.fallback(in: video, near: lastClick)
  }
}

extension InputView: @preconcurrency NSTextInputClient {
  // The emoji picker and dictation can call these at any time. A window that has just become key
  // takes nothing before a click, and a paused guest would type it all on waking up.

  public func insertText(_ string: Any, replacementRange: NSRange) {
    guard acceptsText else { return }
    typing.insert(Self.plain(string), replacing: replacementRange)
  }

  public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    guard acceptsText else { return }
    typing.mark(Self.plain(string), selection: selectedRange, replacing: replacementRange)
  }

  public func unmarkText() {
    typing.unmark()
  }

  /// A command from the text system: a key that types no text, such as an arrow or Return, or
  /// something dictation asked for. AppKit sends `noop:` for keys that mean nothing to it.
  public override func doCommand(by selector: Selector) {
    guard acceptsText else { return }
    typing.command(selector)
  }

  public func selectedRange() -> NSRange { typing.composer.selectedRange }
  public func markedRange() -> NSRange { typing.composer.markedRange }
  public func hasMarkedText() -> Bool { typing.composer.hasMarkedText }

  public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
    -> NSAttributedString?
  {
    // What was typed into a password field is not handed back to the text system.
    guard typing.editor?.isPassword != true, let found = typing.composer.substring(in: range)
    else { return nil }
    actualRange?.pointee = found.range
    return NSAttributedString(string: found.text)
  }

  public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

  /// Where macOS puts candidate windows, the accent panel and the emoji picker. Android only
  /// reports its caret, so every range gets the caret's rectangle.
  public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    actualRange?.pointee = range
    guard let window else { return .zero }
    return window.convertToScreen(convert(caretRect, to: nil))
  }

  public func characterIndex(for point: NSPoint) -> Int { NSNotFound }

  private static func plain(_ string: Any) -> String {
    (string as? String) ?? (string as? NSAttributedString)?.string ?? ""
  }
}
