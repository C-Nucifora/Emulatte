import AppLaunchers
import Foundation
import Testing

@Suite("Launcher ownership")
struct LauncherLedgerTests {
  private let instance = "/instances/a"

  @Test func onlyAnAppThisInstanceListedCanGoMissing() {
    var ledger = LauncherLedger()
    #expect(ledger.update(["notes", "maps"], instance: instance) == [])
    #expect(ledger.update(["maps", "chess"], instance: "/instances/b") == [])
    let missing = ledger.update([], instance: instance)
    #expect(missing == ["notes", "maps"])
    // Another instance still has maps, so its launcher stays.
    #expect(ledger.forget(missing, instance: instance) == ["notes"])
    #expect(ledger.update(["chess"], instance: "/instances/b") == ["maps"])
  }

  @Test func anAppThatIsUpdatingIsNotForgottenOrRemoved() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes"], instance: instance)
    let missing = ledger.update([], instance: instance)
    #expect(missing == ["notes"])
    // The second list decides, and by then the app is back.
    #expect(missing.subtracting(["notes"]).isEmpty)
    #expect(ledger.update(["notes"], instance: instance) == [])
  }

  @Test func aMissingAppIsReportedUntilItsLauncherIsGone() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes"], instance: instance)
    // Emulatte can quit between the two lists.
    #expect(ledger.update([], instance: instance) == ["notes"])
    #expect(ledger.update([], instance: instance) == ["notes"])
    #expect(ledger.forget(["notes"], instance: instance) == ["notes"])
    #expect(ledger.update([], instance: instance) == [])
  }

  @Test func anExternalEngineNeverReportsMissingAppsButProtectsItsOwn() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes"], instance: instance)
    ledger.replaceAttached(["notes"])
    ledger.retire(into: instance) { _ in true }
    #expect(ledger.update([], instance: instance) == [])
    ledger.replaceAttached([])
    #expect(ledger.update([], instance: instance) == ["notes"])
  }

  @Test func aDeletedInstanceHandsOverItsApps() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes", "maps"], instance: "/instances/gone")
    ledger.retire(into: instance) { $0 == "/instances/gone" }
    #expect(ledger.update(["maps"], instance: instance) == ["notes"])
  }

  @Test func switchingBeforeTheSecondListKeepsTheFirstOwner() {
    let other = "/instances/b"
    var ledger = LauncherLedger()
    _ = ledger.update(["notes"], instance: instance)
    _ = ledger.update(["notes"], instance: other)
    #expect(ledger.update([], instance: instance) == ["notes"])

    // Only the second instance confirms an uninstall. The first was updating.
    let missing = ledger.update([], instance: other)
    #expect(missing == ["notes"])
    #expect(ledger.forget(missing, instance: other) == [])
    #expect(ledger.update(["notes"], instance: instance) == [])
  }

  @Test func theLastUninstallRemovesASharedLauncher() throws {
    let other = "/instances/b"
    let notes = "com.example.notes/com.example.notes.Main"
    var ledger = LauncherLedger()
    _ = ledger.update([notes], instance: instance)
    _ = ledger.update([notes], instance: other)

    let missing = ledger.update([], instance: instance)
    #expect(missing == [notes])
    #expect(ledger.forget(missing, instance: instance) == [])

    // Switching instances reloads the ledger from preferences.
    let saved = try JSONEncoder().encode(ledger)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: saved)
    let last = ledger.update([], instance: other)
    #expect(last == [notes])
    #expect(ledger.forget(last, instance: other) == [notes])
    #expect(ledger.update([], instance: instance) == [])
    #expect(ledger.update([], instance: other) == [])
  }
}
