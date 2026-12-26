import AppLaunchers
import Foundation
import Lifecycle
import PlayerCore
import Testing

@testable import Emulatte

@Suite("A launcher that waits")
@MainActor
struct LauncherWaitTests {
  @Test func anyAnswerTakesTheSilenceMessageBack() {
    for name in [
      RuntimeManager.wakeHeard, RuntimeManager.wakeReady, RuntimeManager.startFailed,
      RuntimeManager.otherAndroid, RuntimeManager.switchingAndroid,
    ] {
      let launcher = LauncherDelegate(
        app: GuestApp(package: "com.example.notes", activity: ".Main", label: "Notes"),
        owner: .instance(UUID()))
      #expect(launcher.waitingMessage == LauncherText.waiting)
      launcher.silence = ManagerSilence(at: .now - ManagerSilence.limit)
      #expect(launcher.waitingMessage == LauncherText.silent)
      launcher.receivedWake(Notification(name: name))
      #expect(launcher.waitingMessage == LauncherText.waiting)
    }
  }
}
