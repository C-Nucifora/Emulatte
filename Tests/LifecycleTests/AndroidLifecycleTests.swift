import Foundation
import Lifecycle
import Testing

@Suite("Android in the background")
struct AndroidLifecycleTests {
  private var state = AndroidLifecycle.State(
    phase: .stopped, local: true, configured: true, keepReady: false, pauseAfterLastApp: false,
    hasApps: false, hasSystemWindow: false, hasLibraryWindow: false, busy: false,
    mirrorsNotifications: false)
  private var policy = AndroidLifecycle()

  @Test func installCanAskForAttentionAfterTheLastWindowCloses() {
    func regular(
      _ install: AndroidLifecycle.Install?, library: Bool = false, system: Bool = false
    ) -> Bool {
      AndroidLifecycle.needsDockIcon(libraryOpen: library, systemOpen: system, installing: install)
    }
    #expect(regular(.app, library: true))
    #expect(regular(.app))
    #expect(regular(.app, system: true))
    #expect(!regular(nil))
    #expect(!regular(.gameData))
    #expect(regular(nil, library: true))
    #expect(regular(nil, system: true))
  }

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

  @Test(arguments: [false, true])
  mutating func dockLaunchDuringPauseResumesOnlyIfStillWaiting(cancel: Bool) {
    state.phase = .running
    state.pauseAfterLastApp = true
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
    #expect(policy.handle(.graceElapsed, in: state) == .pause)
    let transition = AndroidLifecycle.PauseTransition.pausing
    state.busy = true
    var waiting = Set<Int32>([7])
    state.hasApps = true
    #expect(policy.handle(.openApp, in: state) == .none)
    if cancel {
      waiting.remove(7)
      state.hasApps = false
      #expect(policy.handle(.appClosed, in: state) == .none)
    }
    state.phase = .paused
    #expect(
      transition.shouldResume(phase: state.phase, waiting: waiting, isRunning: { _ in true })
        == !cancel)
  }

  @Test func aQueuedExitDoesNotWakeAndroidButAnotherLauncherCan() {
    let transition = AndroidLifecycle.PauseTransition.pausing
    let isRunning: (Int32) -> Bool = { $0 == 8 }
    #expect(!transition.shouldResume(phase: .paused, waiting: [7], isRunning: isRunning))
    #expect(transition.shouldResume(phase: .paused, waiting: [7, 8], isRunning: isRunning))
  }

  @Test func windowFocusSurvivesLauncherExitWithoutRepeatingAResume() {
    var transition = AndroidLifecycle.PauseTransition.pausing
    transition.focusWindow()
    #expect(transition.shouldResume(phase: .paused, waiting: [], isRunning: { _ in false }))
    #expect(!transition.shouldResume(phase: .running, waiting: [7], isRunning: { _ in true }))
    transition = .resuming
    transition.focusWindow()
    #expect(!transition.shouldResume(phase: .paused, waiting: [7], isRunning: { _ in true }))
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

  @Test(arguments: [false, true])
  mutating func aResumeByHandLastsUntilAnAppCloses(duringPause: Bool) {
    state.keepReady = true
    state.phase = duringPause ? .running : .paused
    state.busy = duringPause
    #expect(policy.handle(.resumedByUser, in: state) == .none)
    if duringPause {
      state.phase = .paused
      #expect(policy.handle(.activityChanged, in: state) == .none)
    }
    state.busy = false
    state.phase = .running
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.hasApps = true
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.hasApps = false
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
    #expect(policy.handle(.graceElapsed, in: state) == .pause)
  }

  @Test(arguments: [false, true])
  mutating func installPromptCanResumeAfterTheLastAppCloses(duringPause: Bool) {
    state.pauseAfterLastApp = true
    state.phase = duringPause ? .running : .paused
    state.busy = true
    state.installing = .app
    #expect(policy.handle(.appClosed, in: state) == .none)
    state.hasSystemWindow = true
    state.phase = .paused
    policy.reset(keepingLastAppClose: true)
    state.phase = .running
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.hasSystemWindow = false
    #expect(policy.handle(.activityChanged, in: state) == .none)
    state.busy = false
    state.installing = nil
    #expect(policy.handle(.activityChanged, in: state) == .schedulePause)
    #expect(policy.handle(.graceElapsed, in: state) == .pause)
  }

  @Test mutating func stoppingAndroidClearsBothTheTimerAndTheLastExit() {
    state.phase = .running
    state.pauseAfterLastApp = true
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
    policy.reset(keepingLastAppClose: false)
    #expect(policy.handle(.graceElapsed, in: state) == .none)
    #expect(policy.handle(.activityChanged, in: state) == .none)
  }

  @Test mutating func resumingByHandCancelsAPauseAfterTheLastAppCloses() {
    state.pauseAfterLastApp = true
    state.phase = .paused
    #expect(policy.handle(.appClosed, in: state) == .none)
    #expect(policy.handle(.resumedByUser, in: state) == .none)
    state.phase = .running
    #expect(policy.handle(.activityChanged, in: state) == .none)
    #expect(policy.handle(.appClosed, in: state) == .schedulePause)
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

  @Test mutating func endingAnIdleAndroidNeverAsks() {
    // Refreshing the app list or choosing a file is busy, but nothing is lost with it.
    state.busy = true
    state.hasSystemWindow = true
    state.hasLibraryWindow = true
    state.mirrorsNotifications = true
    for phase in [AndroidLifecycle.Phase.running, .paused] {
      state.phase = phase
      for local in [true, false] {
        state.local = local
        #expect(state.warning(before: .stop) == nil)
        #expect(state.warning(before: .quit) == nil)
      }
    }
  }

  @Test mutating func openAppsAskWithoutOtherWork() throws {
    state.phase = .running
    state.hasApps = true
    let stop = try #require(state.warning(before: .stop))
    #expect(stop.title == "Stop Android?")
    #expect(stop.detail == "Your Android apps will close. You may lose unsaved changes.")
    #expect(stop.cancel == "Cancel" && stop.proceed == "Stop Android")
    let quit = try #require(state.warning(before: .quit))
    #expect(quit.title == "Quit Emulatte and stop Android?")
    #expect(quit.detail == stop.detail)
    #expect(quit.cancel == "Cancel" && quit.proceed == "Quit Emulatte")
    state.phase = .paused
    #expect(state.warning(before: .stop) == stop)
    #expect(state.warning(before: .quit) == quit)
  }

  @Test(arguments: AndroidLifecycle.Ending.allCases)
  mutating func workAsksWithoutWindowsAndSaysWhatIsLost(_ ending: AndroidLifecycle.Ending) throws {
    state.phase = .running
    state.installing = .app
    // Android can install the app or save the last file before its reply arrives.
    let installing = try #require(state.warning(before: ending)).detail
    #expect(installing.contains("Android may still finish"))
    #expect(installing.contains("Check the installed version"))
    state.installing = .gameData
    let copying = try #require(state.warning(before: ending)).detail
    #expect(copying.contains("The app stays installed"))
    #expect(copying.contains("Some game data may be missing"))
    #expect(copying.contains("restarts the copy"))
    #expect(!copying.contains("unsaved changes"))
    state.installing = nil
    state.transferring = true
    let sending = try #require(state.warning(before: ending)).detail
    #expect(sending.contains("A file is still being copied"))
    #expect(!sending.contains("unsaved changes"))
    state.installing = .app
    state.hasApps = true
    let all = try #require(state.warning(before: ending)).detail
    #expect(all.components(separatedBy: "\n\n").count == 3)
  }

  /// The engine survives, but the app windows and the copies are this Mac's.
  @Test mutating func detachingAsksAboutWhatThisMacOwns() throws {
    state.phase = .running
    state.local = false
    state.hasApps = true
    let detach = try #require(state.warning(before: .stop))
    #expect(detach.title == "Disconnect from Android?" && detach.proceed == "Disconnect")
    let quit = try #require(state.warning(before: .quit))
    #expect(quit.title == "Quit Emulatte?" && quit.proceed == "Quit Emulatte")
    for warning in [detach, quit] {
      #expect(!warning.title.contains("stop Android"))
      #expect(warning.detail.contains("apps will close"))
    }
  }

  @Test(arguments: AndroidLifecycle.Ending.allCases)
  mutating func onlyAStartedEngineAsksDuringAStart(_ ending: AndroidLifecycle.Ending) throws {
    for phase in [AndroidLifecycle.Phase.starting, .waitingForAndroid] {
      state.phase = phase
      state.engineRunning = false
      // Images still being prepared, or an engine that somebody else started.
      #expect(state.warning(before: ending) == nil)
      state.engineRunning = true
      let warning = try #require(state.warning(before: ending))
      #expect(warning.title == "Stop Android while it starts?")
      #expect(warning.cancel == "Keep Starting" && warning.proceed == "Stop Android")
    }
  }

  @Test mutating func quittingInterruptsDownloadsEvenWhenAndroidIsStopped() throws {
    for phase in [
      AndroidLifecycle.Phase.stopped, .starting, .waitingForAndroid, .running, .paused, .stopping,
    ] {
      state.phase = phase
      for image in [false, true] {
        for fdroid in [false, true] where image || fdroid {
          state.installingImage = image
          state.downloadingFDroid = fdroid
          #expect(state.warning(before: .stop) == nil)
          let warning = try #require(state.warning(before: .quit))
          #expect(warning.detail.contains("Android setup") == image)
          #expect(warning.detail.contains("F-Droid") == fdroid)
          #expect(warning.cancel == "Cancel" && warning.proceed == "Quit Emulatte")
          if phase == .stopped { #expect(warning.title == "Quit Emulatte?") }
        }
      }
    }
  }

  @Test func repeatedQuitOnlyAsksAboutNewDownloads() {
    for phase in [AndroidLifecycle.Phase.stopping, .stopped] {
      func asks(download: Int?, confirmed: Int?, image: Bool = false) -> Bool {
        AndroidLifecycle.needsQuitConfirmation(
          phase: phase, installingImage: image, download: download, confirmedDownload: confirmed)
      }
      #expect(asks(download: 7, confirmed: nil))
      #expect(!asks(download: 7, confirmed: 7))
      #expect(!asks(download: nil, confirmed: 7))
      #expect(asks(download: 8, confirmed: 7))
      #expect(asks(download: 7, confirmed: 7, image: true))
    }
  }

  @Test mutating func downloadsDoNotReplaceTheWarningAboutOpenApps() throws {
    state.phase = .running
    state.hasApps = true
    state.downloadingFDroid = true
    let warning = try #require(state.warning(before: .quit))
    #expect(warning.detail.contains("F-Droid"))
    #expect(warning.detail.contains("unsaved changes"))
    #expect(state.warning(before: .stop)?.detail.contains("F-Droid") == false)
  }

  @Test mutating func everyCombinationAsksExactlyWhenSomethingIsLost() {
    for phase in [
      AndroidLifecycle.Phase.stopped, .starting, .waitingForAndroid, .running, .paused, .stopping,
    ] {
      for bits in 0..<128 {
        func on(_ bit: Int) -> Bool { bits & (1 << bit) != 0 }
        state.phase = phase
        state.local = on(0)
        state.hasApps = on(1)
        state.transferring = on(2)
        state.engineRunning = on(3)
        state.busy = on(4)
        state.pauseAfterLastApp = on(5)
        state.hasSystemWindow = on(6)
        for installing in [nil, AndroidLifecycle.Install.app, .gameData] {
          state.installing = installing
          let expected =
            switch phase {
            case .starting, .waitingForAndroid: state.engineRunning
            case .running, .paused: state.hasApps || state.transferring || installing != nil
            // Nothing runs, or stopping has already cancelled it. Force Stop has its own question.
            case .stopped, .stopping: false
            }
          for ending in AndroidLifecycle.Ending.allCases {
            for ready in [false, true] {
              state.keepReady = ready
              #expect((state.warning(before: ending) != nil) == expected)
            }
          }
        }
      }
    }
  }
}
