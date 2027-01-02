import Foundation

/// A key going down or up, as the window received it.
public struct ControlsKeyEvent: Equatable, Sendable {
  /// A Mac virtual key code. Modifier keys use theirs too.
  public var code: UInt16
  public var isDown: Bool
  public var isRepeat: Bool
  /// Whether Command is held. Command shortcuts belong to the Mac.
  public var hasCommand: Bool
  /// Monotonic seconds, from the same clock as every other call.
  public var time: TimeInterval

  public init(
    code: UInt16, isDown: Bool, isRepeat: Bool = false, hasCommand: Bool = false,
    time: TimeInterval
  ) {
    self.code = code
    self.isDown = isDown
    self.isRepeat = isRepeat
    self.hasCommand = hasCommand
    self.time = time
  }
}

/// Something the mouse or trackpad did.
public struct ControlsPointerEvent: Equatable, Sendable {
  public enum Change: Equatable, Sendable {
    case buttonDown(MouseButton)
    case buttonUp(MouseButton)
    /// Movement in points. Right and down are positive.
    case moved(dx: Double, dy: Double)
    /// `scrollingDeltaX` and `scrollingDeltaY`, unconverted.
    case scrolled(dx: Double, dy: Double, isPrecise: Bool)
    case magnified(Double, phase: GesturePhase)
    case rotated(degrees: Double, phase: GesturePhase)
  }

  public var change: Change
  public var time: TimeInterval

  public init(_ change: Change, time: TimeInterval) {
    self.change = change
    self.time = time
  }
}

/// Receives the fingers. Positions are fractions of the display from its top
/// left, as `EngineCommand.touch` takes them.
@MainActor
public protocol ControlsSink: AnyObject {
  func touchDown(contact id: Int, x: Double, y: Double)
  func touchMove(contact id: Int, x: Double, y: Double)
  func touchUp(contact id: Int, x: Double, y: Double)
  /// Send the whole set of contacts now. The engine replaces the set each time,
  /// so changes must not be saved up past this call.
  func touchesDidChange()
}

/// A nil reading tells the engine to restore the upright phone.
@MainActor
public protocol MotionSink: AnyObject {
  func setMotion(_ reading: MotionReading?)
}

/// The game controls of one display window.
///
/// `handle` returns true when the event was used. The window treats any other
/// event as it would without game controls.
@MainActor
public final class ControlsSession {
  /// The backtick key, left of 1 on an ANSI keyboard.
  public nonisolated static let defaultToggleKey: UInt16 = 50
  private static let escapeKey: UInt16 = 53
  private static let commandKeys: Set<UInt16> = [54, 55]
  /// Points of trackpad scrolling that count as one wheel step.
  private static let pointsPerScrollStep = 40.0

  /// Switches the mapping off and on. It does nothing while the profile has no
  /// controls, so that it can be typed.
  public let toggleKey: UInt16
  /// While false every input passes through, so the mouse works as usual.
  public private(set) var isEnabled = true
  /// Called after anything that may have changed capture, ticking or enabling.
  public var onChange: (() -> Void)?
  /// The monitor can lose focus while the view still holds a drag or waits to send it.
  package var onPointerCancel: (() -> Void)?
  /// Recheck held buttons when the mapping forgets its presses. The trigger
  /// release threshold is nil while Android owns the controller.
  package var onControllerReset: ((_ mappedTriggerRelease: Double?) -> Void)? {
    didSet { resetController() }
  }
  public private(set) weak var sink: (any ControlsSink)?

  public weak var motionSink: (any MotionSink)?

  private var engine = ControlEngine()
  /// Buttons whose press went to the window, whose release must follow it.
  private var passedButtons: Set<MouseButton> = []
  /// Keys the session used itself, whose release it also takes.
  private var takenKeys: Set<UInt16> = []
  private var isPointerReserved = false

  public init(
    profile: ControlProfile, width: Double, height: Double, sink: any ControlsSink,
    toggleKey: UInt16 = ControlsSession.defaultToggleKey
  ) throws(ProfileError) {
    self.toggleKey = toggleKey
    self.sink = sink
    _ = try engine.load(profile)
    _ = engine.setDisplaySize(width: width, height: height)
  }

  public var profile: ControlProfile { engine.profile }
  /// The host hides and locks the pointer for mouse-look and mouse tilt.
  public var isPointerCaptured: Bool { engine.isMouseLookCaptured || engine.mouseTiltIndex != nil }
  /// Whether anything moves with time alone, so `tick` is due each refresh.
  public var needsTicks: Bool { engine.needsTicks }

  /// Standalone swipes and wheel taps also use playback.
  var isPlayingMacro: Bool {
    engine.states.indices.contains { index in
      guard engine.states[index].playback != nil else { return false }
      if case .macro = profile.controls[index].kind { return true }
      return false
    }
  }

  public struct MacroProgress: Equatable, Sendable {
    public let label: String
    /// Runs after the current one.
    public let repeatsLeft: Int
  }

  public var repeatingMacros: [MacroProgress] {
    engine.states.indices.compactMap { index in
      guard let play = engine.states[index].playback, play.runCount > 1 else { return nil }
      let label = profile.controls[index].label
      return MacroProgress(label: label.isEmpty ? "Macro" : label, repeatsLeft: play.repeatsLeft)
    }
  }
  /// Fingers the controls have down.
  public var contactCount: Int { engine.contactCount }
  /// Whether a controller drives the game, and so must not also reach the guest.
  public var usesController: Bool { isEnabled && profile.usesController }

  /// Keys that are driving a control.
  public var heldKeys: Set<UInt16> {
    Set(
      engine.claims.keys.compactMap { binding in
        if case .key(let code) = binding { code } else { nil }
      })
  }

  // MARK: - State

  package func resetController() {
    onControllerReset?(usesController ? ControlEngine.triggerRelease : nil)
  }

  /// Lifts everything and replaces the profile. An invalid profile changes
  /// nothing.
  public func load(_ profile: ControlProfile) throws(ProfileError) {
    let wasMoving = engine.motion.isActive
    let updates = try engine.load(profile)
    if wasMoving { motionSink?.setMotion(nil) }
    deliver(updates, width: engine.width, height: engine.height)
    resetController()
    onChange?()
  }

  /// The display's size in pixels, or zero while there is no picture. A change
  /// lifts everything.
  public func setDisplaySize(width: Double, height: Double) {
    // The lifts are at positions of the old size.
    let old = (width: engine.width, height: engine.height)
    let wasMoving = engine.motion.isActive
    deliver(engine.setDisplaySize(width: width, height: height), width: old.width, height: old.height)
    if wasMoving && !engine.motion.isActive { motionSink?.setMotion(nil) }
    if old != (engine.width, engine.height) { resetController() }
    onChange?()
  }

  public func setEnabled(_ enabled: Bool) {
    guard enabled != isEnabled else { return }
    isEnabled = enabled
    if !enabled {
      run(.focusLost, at: 0)
      // The window's own finger is still down.
      if isPointerReserved { run(.reserveContacts(1), at: 0) }
    }
    resetController()
    onChange?()
  }

  public func toggleEnabled() { setEnabled(!isEnabled) }

  /// Lifts everything and lets go of the pointer. Call it when the window loses
  /// the keyboard or a menu, sheet or editor takes over.
  public func focusLost() {
    passedButtons = []
    takenKeys = []
    isPointerReserved = false
    onPointerCancel?()
    run(.focusLost, at: 0)
    resetController()
  }

  /// Called by the window before it disconnects the engine.
  public func close() {
    focusLost()
    onPointerCancel = nil
    motionSink = nil
  }

  /// The Game menu works even when the profile has no shake binding.
  public func shake(at time: TimeInterval) {
    if isEnabled { run(.shake, at: time) }
  }

  /// AppKit can deliver the action while the Game menu still has the keyboard.
  /// A tick in that mode would cancel the shake before the user felt it.
  package func shakeAfterMenuTracking(
    on loop: RunLoop = .main, if allowed: @escaping @MainActor @Sendable () -> Bool
  ) {
    loop.perform(inModes: [.default]) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, allowed() else { return }
        self.shake(at: ProcessInfo.processInfo.systemUptime)
      }
    }
  }

  public func releasePointerCapture() {
    run(.setMouseCapture(false), at: 0)
  }

  /// Call before the window puts its own finger down. False means the controls
  /// hold all ten contacts.
  public func reservePointerContact() -> Bool {
    if isPointerReserved { return true }
    guard engine.contactCount < ControlEngine.contactLimit else { return false }
    isPointerReserved = true
    run(.reserveContacts(1), at: 0)
    return true
  }

  public func releasePointerContact() {
    guard isPointerReserved else { return }
    isPointerReserved = false
    run(.reserveContacts(0), at: 0)
  }

  public func tick(at time: TimeInterval) {
    run(.tick, at: time)
  }

  // MARK: - Input

  func releaseKeys(_ codes: [UInt16], at time: TimeInterval) {
    takenKeys.subtract(codes)
    run(.keysUp(codes), at: time)
  }

  public func handle(_ event: ControlsKeyEvent) -> Bool {
    guard event.isDown else {
      let wasTaken = takenKeys.remove(event.code) != nil
      let wasHeld = run(.keyUp(event.code), at: event.time)
      return wasTaken || wasHeld
    }
    if event.hasCommand || Self.commandKeys.contains(event.code) {
      // AppKit sends no key up while Command is held.
      let keys = heldKeys.sorted()
      if !keys.isEmpty { run(.keysUp(keys), at: event.time) }
      return false
    }
    if event.isRepeat {
      return takenKeys.contains(event.code) || (isEnabled && binds(event.code))
    }
    if event.code == toggleKey && !profile.controls.isEmpty {
      takenKeys.insert(event.code)
      toggleEnabled()
      return true
    }
    if event.code == Self.escapeKey && isPointerCaptured {
      takenKeys.insert(event.code)
      run(.setMouseCapture(false), at: event.time)
      return true
    }
    return isEnabled && run(.keyDown(event.code), at: event.time)
  }

  public func handle(_ event: ControlsPointerEvent) -> Bool {
    switch event.change {
    case .buttonDown(let button):
      let used = isEnabled && run(.mouseDown(button), at: event.time)
      // A captured pointer is hidden, so a click nothing uses is dropped.
      if used || isPointerCaptured { return true }
      passedButtons.insert(button)
      return false
    case .buttonUp(let button):
      let used = run(.mouseUp(button), at: event.time)
      if passedButtons.remove(button) != nil { return false }
      return used || isPointerCaptured
    case .moved(let dx, let dy):
      guard isPointerCaptured else { return false }
      run(.pointerDelta(dx: dx, dy: dy), at: event.time)
      return true
    case .scrolled(let dx, let dy, let isPrecise):
      guard isEnabled else { return false }
      let used = run(
        .scroll(
          dx: Self.scrollSteps(dx, isPrecise: isPrecise),
          dy: Self.scrollSteps(dy, isPrecise: isPrecise)), at: event.time)
      return used || isPointerCaptured
    case .magnified(let change, let phase):
      return isEnabled && run(.magnify(change, phase: phase), at: event.time)
    case .rotated(let degrees, let phase):
      return isEnabled && run(.rotate(degrees: degrees, phase: phase), at: event.time)
    }
  }

  /// The whole state of a controller, on every change and on disconnect.
  public func handle(_ controller: ControllerState, at time: TimeInterval) -> Bool {
    isEnabled && run(.controller(controller), at: time)
  }

  private static func scrollSteps(_ delta: Double, isPrecise: Bool) -> Double {
    if isPrecise { return delta / pointsPerScrollStep }
    // A slow wheel reports less than one line for a whole notch.
    return delta != 0 && abs(delta) < 1 ? (delta < 0 ? -1 : 1) : delta
  }

  private func binds(_ code: UInt16) -> Bool {
    profile.controls.contains { $0.allBindings.contains(.key(code)) }
  }

  // MARK: - Output

  @discardableResult
  private func run(_ input: GameInput, at time: TimeInterval) -> Bool {
    let wasMoving = engine.motion.isActive
    let response = engine.handle(input, at: time)
    // A window that never drove motion must leave the other windows alone.
    if wasMoving && !engine.motion.isActive {
      motionSink?.setMotion(nil)
    } else if let reading = response.motion {
      motionSink?.setMotion(reading)
    }
    deliver(response.updates, width: engine.width, height: engine.height)
    onChange?()
    return response.consumed
  }

  private func deliver(_ updates: [ContactUpdate], width: Double, height: Double) {
    guard !updates.isEmpty, let sink else { return }
    // Send each finger's starting position before it moves and its last
    // position before it lifts. A new touch must also follow any lifts.
    var hasLift = false
    var pending: [Int: ContactPhase] = [:]
    func send() {
      sink.touchesDidChange()
      hasLift = false
      pending = [:]
    }
    for update in updates {
      let x = update.tap?.x ?? update.x / width
      let y = update.tap?.y ?? update.y / height
      switch update.phase {
      case .down:
        if hasLift { send() }
        pending[update.id] = .down
        sink.touchDown(contact: update.id, x: x, y: y)
      case .move:
        if pending[update.id] == .down { send() }
        pending[update.id] = .move
        sink.touchMove(contact: update.id, x: x, y: y)
      case .up:
        if pending[update.id] != nil { send() }
        hasLift = true
        sink.touchUp(contact: update.id, x: x, y: y)
      }
    }
    send()
  }
}
