import TestSupport
import Testing

@testable import Emulatte

/// These stand in for Notification Center, which needs an app bundle. They do
/// not show that macOS removes an alert, or that the app asks at launch.
@Suite("Alerts left in Notification Center")
@MainActor
struct LeftoverAlertsTests {
  @MainActor
  private final class Removed {
    var identifiers: [[String]] = []
  }

  @Test func launchClearsTheAlertsEmulatteLeft() async throws {
    let relay = NotificationRelay()
    let removed = Removed()
    // Outside the macro, which cannot pass these closures on.
    let started = relay.removeLeftoversAtLaunch(
      holdsLauncherLock: true, managedElsewhere: false,
      delivered: { ["org.local.emulatte.relay.left", "org.local.emulatte.other"] },
      withdraw: { removed.identifiers.append($0) })
    let task = try #require(started)
    try await bounded { await task.value }
    #expect(removed.identifiers == [["org.local.emulatte.relay.left"]])
  }

  @Test(arguments: [(false, false), (false, true), (true, true)])
  func launchLeavesAnotherCopysAlerts(holdsLauncherLock: Bool, managedElsewhere: Bool) {
    let removed = Removed()
    let task = NotificationRelay().removeLeftoversAtLaunch(
      holdsLauncherLock: holdsLauncherLock, managedElsewhere: managedElsewhere,
      delivered: { ["org.local.emulatte.relay.live"] },
      withdraw: { removed.identifiers.append($0) })
    #expect(task == nil)
    #expect(removed.identifiers.isEmpty)
  }
}
