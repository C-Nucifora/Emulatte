import EngineClient
import Foundation
import GameController

/// Routes one extended controller to the guest while its window has input focus.
@MainActor
public final class GamepadInput {
  // A controller has one change handler shared by all windows in this process.
  private static weak var current: GamepadSession?
  private let control: EngineControl
  private var session: GamepadSession?
  private var mappedTriggerRelease: Double?
  private var stopped = false
  /// Gets each report before the guest does. When it answers true the guest
  /// sees a controller at rest instead. Set by the game controls.
  public var redirect: ((GamepadReport) -> Bool)?

  public init(control: EngineControl) {
    self.control = control
  }

  /// Activate only after a click in the focused Android display.
  public func setActive(_ active: Bool) {
    if !active {
      session?.stop()
      session = nil
      return
    }
    guard !stopped else { return }
    if let session, session === Self.current { return }
    Self.current?.stop()
    let routing = GamepadRouting(
      mappedTriggerRelease: mappedTriggerRelease,
      redirect: { [weak self] in self?.redirect?($0) ?? false },
      post: { [control] in control.post(.gamepad($0)) })
    let session = GamepadSession(routing: routing)
    self.session = session
    Self.current = session
  }

  func reset(mappedTriggerRelease: Double?) {
    self.mappedTriggerRelease = mappedTriggerRelease
    session?.reset(mappedTriggerRelease: mappedTriggerRelease)
  }

  /// Release input before closing the engine connection. Later clicks are ignored.
  public func stop() {
    setActive(false)
    stopped = true
  }

  deinit {
    if let session { Task { @MainActor in session.stop() } }
  }
}

/// Each activation gets fresh callbacks. A late callback cannot reach a new session.
@MainActor
private final class GamepadSession {
  private let routing: GamepadRouting
  private var observers: [NSObjectProtocol] = []
  private var gamepad: GCExtendedGamepad?

  init(routing: GamepadRouting) {
    self.routing = routing
    let changes: [Notification.Name] = [
      .GCControllerDidConnect, .GCControllerDidDisconnect, .GCControllerDidBecomeCurrent,
    ]
    observers = changes.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] note in
        let removed =
          name == .GCControllerDidDisconnect
          ? (note.object as? GCController).map(ObjectIdentifier.init) : nil
        MainActor.assumeIsolated { self?.selectController(excluding: removed) }
      }
    }
    selectController()
  }

  func reset(mappedTriggerRelease: Double?) {
    guard !observers.isEmpty else { return }
    routing.reset(
      holding: gamepad.map(GamepadReport.init) ?? GamepadReport(),
      mappedTriggerRelease: mappedTriggerRelease)
  }

  func stop() {
    guard !observers.isEmpty else { return }
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    releaseGamepad()
  }

  private func selectController(excluding removed: ObjectIdentifier? = nil) {
    guard !observers.isEmpty else { return }
    let connected = GCController.controllers().filter {
      !$0.isSnapshot && ObjectIdentifier($0) != removed
    }
    let current = GCController.current
    let next =
      connected.first { $0 === current }?.extendedGamepad
      ?? connected.lazy.compactMap(\.extendedGamepad).first
    guard next !== gamepad else { return }
    releaseGamepad()
    guard let next else { return }
    gamepad = next
    // GameController delivers changes on the main queue by default.
    next.valueChangedHandler = { [weak self] pad, _ in
      guard let self, self.gamepad === pad else { return }
      self.routing.send(GamepadReport(pad))
    }
    routing.select(GamepadReport(next))
  }

  private func releaseGamepad() {
    gamepad?.valueChangedHandler = nil
    gamepad = nil
    routing.send(GamepadReport())
  }
}

extension GamepadReport {
  fileprivate init(_ pad: GCExtendedGamepad) {
    self.init()
    if pad.buttonA.isPressed { buttons.insert(.a) }
    if pad.buttonB.isPressed { buttons.insert(.b) }
    if pad.buttonX.isPressed { buttons.insert(.x) }
    if pad.buttonY.isPressed { buttons.insert(.y) }
    if pad.leftShoulder.isPressed { buttons.insert(.leftShoulder) }
    if pad.rightShoulder.isPressed { buttons.insert(.rightShoulder) }
    if pad.leftThumbstickButton?.isPressed == true { buttons.insert(.leftStick) }
    if pad.rightThumbstickButton?.isPressed == true { buttons.insert(.rightStick) }
    if pad.buttonMenu.isPressed { buttons.insert(.start) }
    if pad.buttonOptions?.isPressed == true { buttons.insert(.select) }
    if pad.buttonHome?.isPressed == true { buttons.insert(.mode) }

    // GameController's vertical stick axes point up. Android's point down.
    leftX = pad.leftThumbstick.xAxis.value
    leftY = -pad.leftThumbstick.yAxis.value
    rightX = pad.rightThumbstick.xAxis.value
    rightY = -pad.rightThumbstick.yAxis.value
    leftTrigger = pad.leftTrigger.value
    rightTrigger = pad.rightTrigger.value
    hatX = (pad.dpad.right.isPressed ? 1 : 0) - (pad.dpad.left.isPressed ? 1 : 0)
    hatY = (pad.dpad.down.isPressed ? 1 : 0) - (pad.dpad.up.isPressed ? 1 : 0)
  }
}
