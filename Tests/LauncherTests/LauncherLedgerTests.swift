import AppLaunchers
import Foundation
import Testing

@Suite("Launcher ownership")
struct LauncherLedgerTests {
  private let instance = "/instances/a"

  @Test func aPartialInventoryCannotRemoveLaunchersOrPlacements() throws {
    var ledger = LauncherLedger(rebuilding: true)
    _ = ledger.record(["notes"], instance: instance, confirming: ["missing"]) { _ in
      Issue.record("Retired an owner during recovery")
      return true
    }
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: JSONEncoder().encode(ledger))
    ledger.finishRecovery(managed: [instance], requiresAttached: true)
    #expect(ledger.needsInventory)
    #expect(!ledger.forget(instance: instance) { _ in Issue.record("Removed a launcher") })
    _ = ledger.record(["notes"], instance: nil) { _ in true }
    ledger.finishRecovery(managed: [instance, "/instances/b"], requiresAttached: true)
    #expect(ledger.needsInventory)
    _ = ledger.record([], instance: "/instances/b") { _ in true }
    ledger.finishRecovery(managed: [instance, "/instances/b"], requiresAttached: true)
    #expect(!ledger.needsInventory)
    #expect(ledger.forget(instance: instance) { _ in Issue.record("Removed a shared launcher") })
  }

  @Test func releaseBuildsResumeWithoutAnExternalEngine() {
    var ledger = LauncherLedger(rebuilding: true)
    _ = ledger.record(["notes"], instance: instance) { _ in false }
    _ = ledger.record([], instance: instance) { _ in false }
    ledger.finishRecovery(managed: [instance], requiresAttached: false)
    #expect(!ledger.needsInventory)
    let step = ledger.record([], instance: instance, confirming: ["notes", "unknown"]) { _ in false }
    #expect(step == .remove(["notes"], instance: instance))
    var removed: [String] = []
    ledger.forget(["notes", "unknown"], instance: instance) { removed.append($0) }
    #expect(removed == ["notes"])
  }

  @Test func removingAnInstanceTakesOnlyItsLastLaunchersAndPlacements() throws {
    var ledger = LauncherLedger()
    let other = "/instances/b"
    _ = ledger.update(["notes", "maps", "chess", "mail"], instance: instance)
    _ = ledger.update(["chess"], instance: other)
    ledger.replaceAttached(["mail"])
    var moves: [String] = []
    let done = ledger.forget(instance: instance) { app in
      moves.append(app)
      if app == "maps" { throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(!done)
    #expect(moves.sorted() == ["maps", "notes"])
    let saved = try JSONEncoder().encode(ledger)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: saved)
    moves = []
    let retried = ledger.forget(instance: instance) { moves.append($0) }
    #expect(retried && moves == ["maps"])
    var expected = LauncherLedger()
    _ = expected.update(["chess"], instance: other)
    expected.replaceAttached(["mail"])
    #expect(ledger == expected)
    let last = ledger.forget(instance: other) { moves.append($0) }
    #expect(last && moves == ["maps", "chess"])
  }

  @Test func onlyAnAppThisInstanceListedCanGoMissing() {
    var ledger = LauncherLedger()
    #expect(ledger.update(["notes", "maps"], instance: instance) == [])
    #expect(ledger.update(["maps", "chess"], instance: "/instances/b") == [])
    let missing = ledger.update([], instance: instance)
    #expect(missing == ["notes", "maps"])
    // Another instance still has maps, so its launcher stays.
    var removed: [String] = []
    ledger.forget(missing, instance: instance) { removed.append($0) }
    #expect(removed == ["notes"])
    #expect(ledger.update(["chess"], instance: "/instances/b") == ["maps"])
  }

  @Test func switchingBeforeIconWorkKeepsTheNewOwner() throws {
    var ledger = LauncherLedger()
    let other = "/instances/b"
    _ = ledger.update(["notes"], instance: instance)
    let step = ledger.record(["notes"], instance: other) { _ in false }
    #expect(step == .done)
    // B's launcher work never starts. A reloads the saved list and uninstalls notes.
    let saved = try JSONEncoder().encode(ledger)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: saved)
    let missing = ledger.update([], instance: instance)
    ledger.forget(missing, instance: instance) { Issue.record("Unexpected removal of \($0)") }
    #expect(ledger.update([], instance: other) == ["notes"])
  }

  @Test func onlyAppsMissingFromBothListsCanBeRemoved() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes", "maps", "chess"], instance: instance)
    let first = ledger.record(["chess"], instance: instance) { _ in false }
    #expect(first == .recheck(["notes", "maps"]))
    let second = ledger.record(
      ["notes", "new"], instance: instance, confirming: ["notes", "maps"]
    ) { _ in false }
    #expect(second == .remove(["maps"], instance: instance))
    ledger.forget(["maps"], instance: instance) { _ in }
    #expect(ledger.update([], instance: instance) == ["notes", "new", "chess"])
  }

  @Test func aReturningActivityEndsTheCheckEvenIfAnotherDisappears() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes/Main"], instance: instance)
    let first = ledger.record(["notes/Other"], instance: instance) { _ in false }
    #expect(first == .recheck(["notes/Main"]))
    let second = ledger.record(
      ["notes/Main"], instance: instance, confirming: ["notes/Main"]
    ) { _ in false }
    #expect(second == .done)
  }

  @Test func aMissingAppIsReportedUntilItsLauncherIsGone() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes"], instance: instance)
    // Emulatte can quit between the two lists.
    #expect(ledger.update([], instance: instance) == ["notes"])
    #expect(ledger.update([], instance: instance) == ["notes"])
    ledger.forget(["notes"], instance: instance) { _ in }
    #expect(ledger.update([], instance: instance) == [])
  }

  @Test func onlyFailedRemovalsAreRetriedAfterReloading() throws {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes", "maps", "chess"], instance: instance)
    _ = ledger.update(["chess"], instance: "/instances/b")
    let missing = ledger.update([], instance: instance)
    var attempts: [String] = []
    ledger.forget(missing, instance: instance) { id in
      attempts.append(id)
      if id == "notes" { throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(attempts.sorted() == ["maps", "notes"])

    let saved = try JSONEncoder().encode(ledger)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: saved)
    let retry = ledger.update([], instance: instance)
    #expect(retry == ["notes"])
    attempts.removeAll()
    ledger.forget(retry, instance: instance) { attempts.append($0) }
    #expect(attempts == ["notes"])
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
    ledger.forget(missing, instance: other) { Issue.record("Unexpected removal of \($0)") }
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
    ledger.forget(missing, instance: instance) { Issue.record("Unexpected removal of \($0)") }

    // Switching instances reloads the ledger from preferences.
    let saved = try JSONEncoder().encode(ledger)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: saved)
    let last = ledger.update([], instance: other)
    #expect(last == [notes])
    var removed: [String] = []
    ledger.forget(last, instance: other) { removed.append($0) }
    #expect(removed == [notes])
    #expect(ledger.update([], instance: instance) == [])
    #expect(ledger.update([], instance: other) == [])
  }
}
