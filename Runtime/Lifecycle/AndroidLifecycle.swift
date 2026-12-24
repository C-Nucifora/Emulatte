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
    public var busy: Bool

    public init(
      phase: Phase, local: Bool, configured: Bool, keepReady: Bool, pauseAfterLastApp: Bool,
      hasApps: Bool, hasSystemWindow: Bool, busy: Bool
    ) {
      self.phase = phase
      self.local = local
      self.configured = configured
      self.keepReady = keepReady
      self.pauseAfterLastApp = pauseAfterLastApp
      self.hasApps = hasApps
      self.hasSystemWindow = hasSystemWindow
      self.busy = busy
    }

    public var confirmQuit: Bool {
      local && hasApps && (phase == .running || phase == .paused)
    }

    public func offerStop(underPressure: Bool) -> Bool {
      underPressure && local && phase == .paused && !hasApps && !hasSystemWindow
    }
  }

  public enum Event: Equatable {
    case prepare, openApp, appClosed, activityChanged, graceElapsed
    case freeMemory(underPressure: Bool)
  }

  public enum Action: Equatable {
    case none, start, schedulePause, cancelPause, pause, resume, stop
  }

  private var closedApp = false
  private var scheduled = false

  public init() {}

  public mutating func handle(_ event: Event, in state: State) -> Action {
    switch event {
    case .prepare:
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
    case .activityChanged: break
    case .graceElapsed:
      guard scheduled else { return .none }
      scheduled = false
    case .freeMemory(let pressure):
      return state.offerStop(underPressure: pressure) ? .stop : .none
    }

    if !state.pauseAfterLastApp { closedApp = false }
    guard state.local, state.phase == .running, state.keepReady || closedApp,
      !state.hasApps, !state.hasSystemWindow, !state.busy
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
