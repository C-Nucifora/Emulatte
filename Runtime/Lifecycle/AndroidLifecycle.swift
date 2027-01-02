/// The manager supplies current observations again when the grace period ends.
/// No decision to pause or stop survives a change of session.
public struct AndroidLifecycle {
  /// Time to close one app and open another without a pause. The 10 s is a guess, not measured.
  public static let idleGrace: Duration = .seconds(10)

  public enum Phase: Equatable {
    case stopped, starting, waitingForAndroid, running, paused, stopping
  }

  /// The engine can report its new phase before it answers the command.
  public enum PauseTransition {
    case pausing, resuming, pauseThenResume

    /// Focusing a window or choosing Resume has no launcher request in the queue.
    public mutating func focusWindow() {
      if self == .pausing { self = .pauseThenResume }
    }

    /// A launcher can quit before its exit notification reaches the manager.
    public func shouldResume(
      phase: Phase, waiting: some Sequence<Int32>, isRunning: (Int32) -> Bool
    ) -> Bool {
      phase == .paused
        && (self == .pauseThenResume || (self == .pausing && waiting.contains(where: isRunning)))
    }
  }

  /// How far the install that Emulatte is running has got.
  public enum Install { case app, gameData }

  /// Android can ask for confirmation after the last window closes.
  /// Keep the Dock icon so the installer can request attention without taking focus.
  package static func needsDockIcon(
    libraryOpen: Bool, systemOpen: Bool, installing: Install?
  ) -> Bool {
    libraryOpen || systemOpen || installing == .app
  }

  /// Stopping an attached Android only disconnects from it.
  public enum Ending: CaseIterable, Sendable { case stop, quit }

  /// A second Quit during shutdown can offer Force Stop. The engine's exit
  /// also retries Quit. Neither should repeat a warning for the same download.
  package static func needsQuitConfirmation(
    phase: Phase, installingImage: Bool, download: Int?, confirmedDownload: Int?
  ) -> Bool {
    guard phase == .stopping || phase == .stopped else { return true }
    return installingImage || (download != nil && download != confirmedDownload)
  }

  public struct Warning: Equatable {
    public let title: String
    public let detail: String
    public let cancel: String
    public let proceed: String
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
    public var installing: Install?
    /// A file is on its way between the Mac and Android.
    public var transferring: Bool
    public var installingImage: Bool
    public var downloadingFDroid: Bool
    /// Emulatte's own engine process runs, so a start can no longer be dropped for free.
    public var engineRunning: Bool
    /// Notifications appear on the Mac, which only a running Android can send.
    public var mirrorsNotifications: Bool

    public init(
      phase: Phase, local: Bool, configured: Bool, keepReady: Bool, pauseAfterLastApp: Bool,
      hasApps: Bool, hasSystemWindow: Bool, hasLibraryWindow: Bool, busy: Bool,
      mirrorsNotifications: Bool, installing: Install? = nil, transferring: Bool = false,
      engineRunning: Bool = false, installingImage: Bool = false, downloadingFDroid: Bool = false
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
      self.installing = installing
      self.transferring = transferring
      self.engineRunning = engineRunning
      self.installingImage = installingImage
      self.downloadingFDroid = downloadingFDroid
    }

    /// What to ask before Android stops, the Mac disconnects from it or Emulatte quits. Nil if
    /// that costs nothing. An attached Android keeps running, but its app windows belong to this
    /// Mac and close with the connection, and Android then removes the apps' tasks.
    public func warning(before ending: Ending) -> Warning? {
      let warning = sessionWarning(before: ending)
      guard ending == .quit, installingImage || downloadingFDroid else { return warning }
      var losses = [warning?.detail].compactMap { $0 }
      if installingImage {
        losses.append("Android setup is still in progress. Quitting interrupts the download or installation.")
      }
      if downloadingFDroid {
        losses.append("F-Droid is still downloading. If you quit, you’ll need to download it again.")
      }
      let stopsAndroid = local && (phase == .running || phase == .paused || engineRunning)
      return Warning(
        title: stopsAndroid ? "Quit Emulatte and stop Android?" : "Quit Emulatte?",
        detail: losses.joined(separator: "\n\n"), cancel: "Cancel", proceed: "Quit Emulatte")
    }

    private func sessionWarning(before ending: Ending) -> Warning? {
      if phase == .starting || phase == .waitingForAndroid {
        guard engineRunning else { return nil }
        return Warning(
          title: "Stop Android while it starts?",
          detail:
            "Android is still starting and may be writing to its disk. If it cannot shut down cleanly, unsaved changes could be lost.",
          cancel: "Keep Starting", proceed: "Stop Android")
      }
      guard phase == .running || phase == .paused else { return nil }
      var losses: [String] = []
      switch installing {
      case .app:
        losses.append(
          "Emulatte will stop waiting for the installer. Android may still finish an installation you confirmed. Check the installed version before trying again."
        )
      case .gameData:
        losses.append(
          "The app stays installed. Some game data may be missing. Installing again restarts the copy."
        )
      case nil: break
      }
      if transferring {
        losses.append("A file is still being copied. You will need to send or receive it again.")
      }
      if hasApps {
        losses.append("Your Android apps will close. You may lose unsaved changes.")
      }
      guard !losses.isEmpty else { return nil }
      let (title, proceed) =
        switch (ending, local) {
        case (.quit, true): ("Quit Emulatte and stop Android?", "Quit Emulatte")
        case (.quit, false): ("Quit Emulatte?", "Quit Emulatte")
        case (.stop, true): ("Stop Android?", "Stop Android")
        case (.stop, false): ("Disconnect from Android?", "Disconnect")
        }
      return Warning(
        title: title, detail: losses.joined(separator: "\n\n"), cancel: "Cancel", proceed: proceed)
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

  /// An install prompt can wake Android after the last launcher has closed.
  package mutating func reset(keepingLastAppClose: Bool) {
    let pending = keepingLastAppClose && closedApp
    self = Self()
    closedApp = pending
  }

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
      closedApp = false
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
