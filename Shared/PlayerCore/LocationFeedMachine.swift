import EngineClient

public enum LocationAuthorization: Equatable, Sendable {
  case notDetermined, authorized, denied, restricted
  /// The running app has no usage description, so it must not call Core Location.
  case missingUsageDescription
}

/// What the app has to do next, in order.
public enum LocationEffect: Equatable, Sendable {
  case send(EngineCommand)
  /// Turns Android's own location setting on or off.
  case setAndroidLocation(Bool)
  /// Turns it off and on again. Android forgets each app's last known position
  /// only when the setting goes off.
  case resetAndroidLocation
  case requestPermission
  case startUpdates
  case stopUpdates
  /// Call `flush` after this long, unless updates stop first.
  case flush(after: Duration)
  case remember(LocationChoice)
}

public enum LocationStatus: Equatable, Sendable {
  case unavailable, paused, off, needsPlace, fixed
  case askingPermission, waitingForMac, sharingMac
  case denied, restricted, needsNewerBuild, sendFailed
}

/// How Android answered the last request to change its location setting.
public enum AndroidLocationSetting: Equatable, Sendable {
  case unknown, applied, unsupported, failed
}

/// Decides what Android gets for each choice, permission and session change.
/// It holds no Core Location objects or sockets, so tests can drive all of it.
public struct LocationFeedMachine: Sendable {
  private enum Session { case detached, active, suspended }

  /// A late failure only applies to the latest choice, permission or position
  /// sent to the engine. A reading still waiting in the throttle doesn't count.
  public private(set) var run = 0

  /// What Off sends. The engine cannot say "no fix": once it stops answering,
  /// Android repeats the last position it read, which may be the Mac's. This
  /// replaces that with the guest's own built-in place (Mountain View) and a
  /// 1000 km radius, which apps that check accuracy will discard.
  public static let withdrawnFix = LocationFix(
    latitude: 37.422, longitude: -122.084, accuracy: 1_000_000)

  public private(set) var choice = LocationChoice()
  public private(set) var status = LocationStatus.unavailable
  public private(set) var android = AndroidLocationSetting.unknown
  private var session = Session.detached
  private var isUpdating = false
  private var throttle = LocationThrottle()
  /// Android has been sent the Mac's position and has not cleared it since. It
  /// gives apps the last position it read until a newer one replaces it.
  private var mayHoldMac = false

  public init() {}

  /// Android is ready. `authorization` is only read for Mac mode.
  public mutating func attach(
    _ stored: LocationChoice, authorization: @autoclosure () -> LocationAuthorization
  ) -> [LocationEffect] {
    guard session == .detached else { return [] }
    session = .active
    choice = stored
    return apply(byUser: false, authorization)
  }

  /// The user picked something. Only this can ask for permission.
  public mutating func choose(
    _ next: LocationChoice, authorization: @autoclosure () -> LocationAuthorization
  ) -> [LocationEffect] {
    guard session == .active else { return [] }
    choice = next
    return apply(byUser: true, authorization)
  }

  public mutating func authorizationChanged(_ authorization: LocationAuthorization)
    -> [LocationEffect]
  {
    guard session != .detached, choice.mode == .mac else { return [] }
    let reason: LocationStatus
    switch authorization {
    case .authorized:
      guard session == .active, !isUpdating else { return [] }
      run += 1
      return startMac()
    case .denied: reason = .denied
    case .restricted: reason = .restricted
    case .notDetermined:
      // Also the first report while the permission prompt is open.
      guard isUpdating else { return [] }
      reason = .off
    case .missingUsageDescription: return []
    }
    run += 1
    let effects = halt() + revert(reason, forget: true)
    // A paused Android cannot answer. Resuming sets it.
    return session == .active ? effects : effects.filter { $0 != .setAndroidLocation(false) }
  }

  /// Android is pausing.
  public mutating func suspend() -> [LocationEffect] {
    guard session == .active else { return [] }
    session = .suspended
    var effects = halt()
    if choice.mode == .mac { effects.append(.send(.locationOff)) }
    status = .paused
    android = .unknown
    return effects
  }

  public mutating func resume(authorization: @autoclosure () -> LocationAuthorization)
    -> [LocationEffect]
  {
    guard session == .suspended else { return [] }
    session = .active
    return apply(byUser: false, authorization)
  }

  /// Android is stopping or gone.
  public mutating func detach() -> [LocationEffect] {
    guard session != .detached else { return [] }
    var effects = halt()
    if session == .active, choice.mode == .mac { effects.append(.send(.locationOff)) }
    session = .detached
    // Android keeps no position over a restart.
    mayHoldMac = false
    choice = LocationChoice()
    status = .unavailable
    android = .unknown
    return effects
  }

  /// A position from the Mac. Ignored unless Mac mode is running.
  public mutating func macFix(_ fix: LocationFix, at now: ContinuousClock.Instant)
    -> [LocationEffect]
  {
    guard isUpdating else { return [] }
    switch throttle.offer(fix, at: now) {
    case .send: return share(fix)
    case .wait(let delay): return [.flush(after: delay)]
    case .held: return []
    }
  }

  public mutating func flush(at now: ContinuousClock.Instant) -> [LocationEffect] {
    guard isUpdating, let fix = throttle.flush(at: now) else { return [] }
    return share(fix)
  }

  private mutating func share(_ fix: LocationFix) -> [LocationEffect] {
    run += 1
    status = .sharingMac
    mayHoldMac = true
    return [.send(.location(fix))]
  }

  public mutating func sendFailed(in run: Int) {
    if session == .active, run == self.run { status = .sendFailed }
  }

  public mutating func androidAnswered(enabled: Bool, _ answer: AndroidLocationSetting) {
    guard session == .active else { return }
    if !enabled, answer == .applied { mayHoldMac = false }
    if enabled == sharesAPosition { android = answer }
  }

  public var statusText: String {
    let text =
      switch status {
      case .unavailable: "Start Android to choose what location apps see."
      case .paused: "Resume Android to change or share a location."
      case .off: "Android gets no location from this Mac."
      case .needsPlace: "Choose a place. Until then Android gets no location from this Mac."
      case .fixed: "Android apps see \(choice.place?.name ?? "the chosen place")."
      case .askingPermission: "Checking location access…"
      case .waitingForMac: "Waiting for this Mac's location."
      case .sharingMac: "Android apps see this Mac's location."
      case .denied:
        "Allow location access for Emulatte in System Settings, then choose This Mac again."
      case .restricted: "This Mac restricts location access, so Emulatte can't share it."
      case .needsNewerBuild: "Location sharing needs a newer build of Emulatte."
      case .sendFailed: "Could not send the location to Android."
      }
    switch (sharesAPosition, android) {
    case (false, .applied):
      return text + " Android's location setting is off."
    case (false, .unsupported):
      return text + " This Android image cannot turn its location setting off."
        + (mayHoldMac
          ? " Apps can still read this Mac's last shared position until they ask for a new one or Android restarts."
          : " Apps may see a rough placeholder in Mountain View.")
    case (false, .failed):
      return text + " Android has not turned its location setting off."
        + (mayHoldMac ? " Apps can still read this Mac's last shared position." : "")
    case (true, .unsupported) where choice.mode == .fixed && mayHoldMac,
      (true, .failed) where choice.mode == .fixed && mayHoldMac:
      return text
        + " Android could not clear this Mac's last shared position. Apps can still read it until they ask for a new one."
    case (true, .failed):
      return text + " Check that location is on in Android Settings."
    default:
      return text
    }
  }

  private var sharesAPosition: Bool {
    choice.mode == .mac || (choice.mode == .fixed && choice.place != nil)
  }

  private mutating func apply(byUser: Bool, _ authorization: () -> LocationAuthorization)
    -> [LocationEffect]
  {
    run += 1
    let stopped = halt()
    let remembered: [LocationEffect] = byUser ? [.remember(choice)] : []
    android = .unknown
    switch choice.mode {
    case .off:
      status = .off
      return stopped + remembered + withdraw()
    case .fixed:
      guard let place = choice.place else {
        status = .needsPlace
        return stopped + remembered + withdraw()
      }
      status = .fixed
      return stopped + remembered + [
        .send(.location(place.fix)),
        mayHoldMac ? .resetAndroidLocation : .setAndroidLocation(true),
      ]
    case .mac:
      switch authorization() {
      case .authorized:
        return stopped + remembered + startMac()
      case .notDetermined where byUser:
        status = .askingPermission
        return stopped + remembered + withdraw() + [.requestPermission]
      // A remembered choice never opens the macOS prompt.
      case .notDetermined: return stopped + revert(.off, forget: true)
      case .denied: return stopped + revert(.denied, forget: true)
      case .restricted: return stopped + revert(.restricted, forget: true)
      case .missingUsageDescription: return stopped + revert(.needsNewerBuild, forget: false)
      }
    }
  }

  private mutating func startMac() -> [LocationEffect] {
    isUpdating = true
    status = .waitingForMac
    android = .unknown
    return [.setAndroidLocation(true), .startUpdates]
  }

  private mutating func revert(_ reason: LocationStatus, forget: Bool) -> [LocationEffect] {
    choice.mode = .off
    status = reason
    return (forget ? [.remember(choice)] : []) + withdraw()
  }

  private func withdraw() -> [LocationEffect] {
    [.send(.location(Self.withdrawnFix)), .setAndroidLocation(false)]
  }

  private mutating func halt() -> [LocationEffect] {
    throttle = LocationThrottle()
    guard isUpdating else { return [] }
    isUpdating = false
    return [.stopUpdates]
  }
}

extension LocationFix {
  /// A Core Location reading. Its negative values mean "not known".
  public static func measured(
    latitude: Double, longitude: Double, horizontalAccuracy: Double, altitude: Double,
    verticalAccuracy: Double, speed: Double, course: Double
  ) -> LocationFix? {
    guard horizontalAccuracy >= 0 else { return nil }
    // A speed without a direction would move the position due north.
    let moving = course >= 0 && speed > 0
    return LocationFix(
      latitude: latitude, longitude: longitude, altitude: verticalAccuracy > 0 ? altitude : 0,
      accuracy: horizontalAccuracy, speed: moving ? speed : 0, bearing: moving ? course : 0)
  }
}
