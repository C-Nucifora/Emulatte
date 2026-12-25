import Lifecycle
import Testing

@Suite("Launchers at login")
struct LoginRelaunchTests {
  private var relaunch = LoginRelaunch()

  @Test mutating func aLauncherIsNotReopenedUnlessAndroidRunsInTheBackground() {
    #expect(relaunch.update(keepReady: false) == .disable)
    #expect(relaunch.update(keepReady: true) == .enable)
    #expect(relaunch.update(keepReady: false) == .disable)
  }

  @Test mutating func repeatedNewsLeavesTheCountBalanced() {
    // Reopening is on to begin with.
    #expect(relaunch.update(keepReady: true) == nil)
    #expect(relaunch.update(keepReady: false) == .disable)
    #expect(relaunch.update(keepReady: false) == nil)
    #expect(relaunch.update(keepReady: true) == .enable)
    #expect(relaunch.update(keepReady: true) == nil)
  }

  /// What a manager reopened at login does, since no launcher wakes it.
  @Test(arguments: [false, true])
  func aReopenedManagerStartsAndroidOnlyInTheBackground(keepReady: Bool) {
    var policy = AndroidLifecycle()
    let state = AndroidLifecycle.State(
      phase: .stopped, local: true, configured: true, keepReady: keepReady,
      pauseAfterLastApp: false, hasApps: false, hasSystemWindow: false, hasLibraryWindow: true,
      busy: false, mirrorsNotifications: false)
    #expect(policy.handle(.prepare, in: state) == (keepReady ? .start : .none))
  }
}
