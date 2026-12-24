/// The manager supplies current observations again when the grace period ends.
/// No decision to pause or stop survives a change of session.
public struct AndroidLifecycle {
  public static let idleGrace: Duration = .seconds(10)

  public enum Phase: Equatable {
    case stopped, starting, waitingForAndroid, running, paused, stopping
  }

  public struct State {
    public var phase: Phase
    public var local: Bool
    public var configured: Bool
    public var keepReady: Bool
    public var pauseAfterLastApp: Bool
    public var hasApps: Bool
    public var hasSystemWindow: Bool
    public var hasLibraryWindow: Bool
    /// An install, a transfer or other work that a pause or a stop would cut off.
    public var busy: Bool
    /// Notifications appear on the Mac, which only a running Android can send.
    public var mirrorsNotifications: Bool

    public init(
      phase: Phase, local: Bool, configured: Bool, keepReady: Bool, pauseAfterLastApp: Bool,
      hasApps: Bool, hasSystemWindow: Bool, hasLibraryWindow: Bool, busy: Bool,
      mirrorsNotifications: Bool
    ) {
      self.phase = phase
      self.local = local
      self.configured = configured
      self.keepReady = keepReady
      self.pauseAfterLastApp = pauseAfterLastApp
      self.hasApps = hasApps
      self.hasSystemWindow = hasSystemWindow
      self.hasLibraryWindow = hasLibraryWindow
      self.busy = busy
      self.mirrorsNotifications = mirrorsNotifications
    }

    public var confirmQuit: Bool {
      local && hasApps && (phase == .running || phase == .paused)
    }

    /// A running Android counts too. Mirrored notifications can keep an idle
    /// one from ever pausing.
    public func offerStop(underPressure: Bool) -> Bool {
      underPressure && local && !hasApps && !hasSystemWindow
        && (phase == .paused || (phase == .running && !busy))
    }
  }

  public enum Event: Equatable {
    case prepare, openApp, appClosed, activityChanged, graceElapsed
    /// The user resumed Android with a button, not by opening a window.
    case resumedByUser
    case freeMemory(underPressure: Bool)
  }

  public enum Action: Equatable {
    case none, start, schedulePause, cancelPause, pause, resume, stop
  }

  private var closedApp = false
  private var scheduled = false
  /// Keeping Android ready must not undo the user's own resume. Closing an app
  /// ends the exception.
  private var resumedByUser = false

  public init() {}

  public mutating func handle(_ event: Event, in state: State) -> Action {
    switch event {
    case .prepare:
      resumedByUser = false
      if state.keepReady && state.local && state.configured && state.phase == .stopped {
        return .start
      }
    case .openApp:
      let cancel = scheduled
      self = Self()
      switch state.phase {
      case .stopped where state.configured: return .start
      case .paused: return .resume
      default: return cancel ? .cancelPause : .none
      }
    case .appClosed:
      closedApp = state.pauseAfterLastApp
      resumedByUser = false
    case .resumedByUser:
      resumedByUser = true
    case .activityChanged: break
    case .graceElapsed:
      guard scheduled else { return .none }
      scheduled = false
    case .freeMemory(let pressure):
      return state.offerStop(underPressure: pressure) ? .stop : .none
    }

    if !state.pauseAfterLastApp { closedApp = false }
    guard state.local, state.phase == .running,
      (state.keepReady && !resumedByUser) || closedApp,
      !state.hasApps, !state.hasSystemWindow, !state.hasLibraryWindow, !state.busy,
      !state.mirrorsNotifications
    else {
      guard scheduled else { return .none }
      scheduled = false
      return .cancelPause
    }
    if event == .graceElapsed {
      closedApp = false
      return .pause
    }
    guard !scheduled else { return .none }
    scheduled = true
    return .schedulePause
  }
}
