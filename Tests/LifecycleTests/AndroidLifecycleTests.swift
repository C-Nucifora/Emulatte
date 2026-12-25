import Lifecycle
import Testing

@Suite("Android in the background")
struct AndroidLifecycleTests {
  private var state = AndroidLifecycle.State(
    phase: .stopped, local: true, configured: true, keepReady: false, pauseAfterLastApp: false,
    hasApps: false, hasSystemWindow: false, hasLibraryWindow: false, busy: false,
    mirrorsNotifications: false)
  private var policy = AndroidLifecycle()

  @Test mutating func warmStartWaitsForGuestAndHonoursStop() {
    #expect(policy.handle(.prepare, in: state) == .none)
    state.keepReady = true
    #expect(policy.handle(.prepare, in: state) == .start)
    for phase in [AndroidLifecycle.Phase.starting, .waitingForAndroid] {
      state.phase = phase
      #expect(policy.handle(.prepare, in: state) == .none)
      #expect(policy.handle(.activityChanged, in: state) == .none)
    }
    state.phase = .running
    #expect(policy.handle(.activityChanged, in: state) == .schedulePause)
    #expect(policy.handle(.activityChanged, in: state) == .none)
    #expect(policy.handle(.graceElapsed, in: state) == .pause)
    state.phase = .stopped
    #expect(policy.handle(.activityChanged, in: state) == .none)
    #expect(policy.handle(.openApp, in: state) == .start)
  }

  @Test mutating func neverStartsUnconfiguredOrManagesExternalGuest() {
    state.keepReady = true
    state.configured = false
    #expect(policy.handle(.prepare, in: state) == .none)
    #expect(policy.handle(.openApp, in: state) == .none)
    state.configured = true
    state.local = false
    #expect(policy.handle(.prepare, in: state) == .none)
    state.phase = .running
    state.pauseAfterLastApp = true
    #expect(policy.handle(.appClosed, in: state) == .none)
    state.phase = .paused
    #expect(policy.handle(.freeMemory(underPressure: true), in: state) == .none)
  }

  @Test mutating func relaunchCancelsGraceAndPausedAppResumes() {
    state.phase = .running
    state.keepReady = true
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
    #expect(policy.handle(.openApp, in: state) == .cancelPause)
    #expect(policy.handle(.graceElapsed, in: state) == .none)
    state.phase = .paused
    #expect(policy.handle(.openApp, in: state) == .resume)
  }

  @Test mutating func oldPreferenceOnlyPausesAfterLastApp() {
    state.phase = .running
    #expect(policy.handle(.appClosed, in: state) == .none)
    state.pauseAfterLastApp = true
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.hasApps = true
    #expect(policy.handle(.appClosed, in: state) == .none)
    state.hasApps = false
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
    state.busy = true
    #expect(policy.handle(.graceElapsed, in: state) == .none)
    state.busy = false
    #expect(policy.handle(.activityChanged, in: state) == .schedulePause)
    #expect(policy.handle(.graceElapsed, in: state) == .pause)
    #expect(policy.handle(.activityChanged, in: state) == .none)
  }

  @Test mutating func disablingAutomaticPauseForgetsTheLastAppClose() {
    state.phase = .running
    state.pauseAfterLastApp = true
    #expect(AndroidLifecycle.idleGrace == .seconds(10))
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
    state.pauseAfterLastApp = false
    #expect(policy.handle(.activityChanged, in: state) == .cancelPause)
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.pauseAfterLastApp = true
    #expect(policy.handle(.activityChanged, in: state) == .none)
  }

  @Test mutating func rechecksWindowsWorkAndPreferences() {
    state.phase = .running
    state.keepReady = true
    for flag in [
      \AndroidLifecycle.State.hasApps, \.hasSystemWindow, \.hasLibraryWindow, \.busy,
      \.mirrorsNotifications,
    ] {
      #expect(policy.handle(.activityChanged, in: state) == .schedulePause)
      state[keyPath: flag] = true
      #expect(policy.handle(.graceElapsed, in: state) == .none)
      state[keyPath: flag] = false
    }
    #expect(policy.handle(.activityChanged, in: state) == .schedulePause)
    state.keepReady = false
    #expect(policy.handle(.activityChanged, in: state) == .cancelPause)
    #expect(policy.handle(.graceElapsed, in: state) == .none)
  }

  @Test mutating func anOpenLibraryKeepsAndroidRunning() {
    state.phase = .running
    state.keepReady = true
    state.pauseAfterLastApp = true
    state.hasLibraryWindow = true
    #expect(policy.handle(.activityChanged, in: state) == .none)
    #expect(policy.handle(.appClosed, in: state) == .none)
    state.hasLibraryWindow = false
    #expect(policy.handle(.activityChanged, in: state) == .schedulePause)
    // Opening it again during the grace period calls the pause off.
    state.hasLibraryWindow = true
    #expect(policy.handle(.activityChanged, in: state) == .cancelPause)
  }

  @Test mutating func aResumeByHandLastsUntilAnAppCloses() {
    state.keepReady = true
    state.phase = .paused
    #expect(policy.handle(.resumedByUser, in: state) == .none)
    state.phase = .running
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.hasApps = true
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.hasApps = false
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
    #expect(policy.handle(.graceElapsed, in: state) == .pause)
  }

  @Test mutating func turningKeepReadyOnEndsAResumeByHand() {
    state.phase = .running
    state.keepReady = true
    _ = policy.handle(.resumedByUser, in: state)
    #expect(policy.handle(.prepare, in: state) == .schedulePause)
  }

  @Test mutating func pressureOnlyOffersStopAndClickRechecksWindows() {
    for phase in [AndroidLifecycle.Phase.stopped, .starting, .waitingForAndroid, .stopping] {
      state.phase = phase
      #expect(!state.offerStop(underPressure: true))
    }
    state.phase = .running
    state.mirrorsNotifications = true
    #expect(state.offerStop(underPressure: true))
    #expect(policy.handle(.freeMemory(underPressure: true), in: state) == .stop)
    state.busy = true
    #expect(!state.offerStop(underPressure: true))
    state.busy = false
    state.mirrorsNotifications = false
    state.phase = .paused
    #expect(!state.offerStop(underPressure: false))
    #expect(state.offerStop(underPressure: true))
    #expect(policy.handle(.activityChanged, in: state) == .none)
    #expect(policy.handle(.freeMemory(underPressure: true), in: state) == .stop)
    #expect(policy.handle(.freeMemory(underPressure: false), in: state) == .none)
    state.hasSystemWindow = true
    #expect(policy.handle(.freeMemory(underPressure: true), in: state) == .none)
    state.hasSystemWindow = false
    state.hasApps = true
    #expect(policy.handle(.freeMemory(underPressure: true), in: state) == .none)
  }

  @Test mutating func quitAsksAboutOpenAppsOnlyOnALocalGuest() {
    state.phase = .running
    #expect(state.quitWarning == nil)
    state.busy = true
    #expect(state.quitWarning == nil)
    state.hasApps = true
    #expect(state.quitWarning?.title == "Quit Emulatte and stop Android?")
    #expect(state.quitWarning?.detail.contains("unsaved changes") == true)
    state.phase = .paused
    #expect(state.quitWarning != nil)
    state.local = false
    #expect(state.quitWarning == nil)
  }

  @Test mutating func quitSaysWhatAnInstallLoses() throws {
    state.phase = .running
    state.installing = .app
    #expect(try #require(state.quitWarning).detail.contains("still being installed"))
    state.installing = .gameData
    let copying = try #require(state.quitWarning)
    #expect(copying.title == "Quit Emulatte and stop Android?")
    #expect(copying.detail.contains("without all of its data"))
    #expect(!copying.detail.contains("unsaved changes"))
    state.hasApps = true
    #expect(try #require(state.quitWarning).detail.contains("without all of its data"))
    #expect(try #require(state.quitWarning).detail.contains("unsaved changes"))
    // The Mac sends the files, so an attached Android loses the install too.
    state.local = false
    let attached = try #require(state.quitWarning)
    #expect(attached.title == "Quit Emulatte?")
    #expect(!attached.detail.contains("unsaved changes"))
    // Stopping has already cancelled it.
    state.phase = .stopping
    #expect(state.quitWarning == nil)
  }
}
