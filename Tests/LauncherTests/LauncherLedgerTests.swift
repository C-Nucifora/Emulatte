import AppLaunchers
import Foundation
import Testing

@Suite("Launcher ownership")
struct LauncherLedgerTests {
  private let instance = "/instances/a"

  @Test func aPartialInventoryCannotRemoveLaunchersOrPlacements() throws {
    var ledger = LauncherLedger(rebuilding: true)
    _ = ledger.record(["notes"], instance: instance, confirming: ["missing"])
    #expect(ledger.deleted { _ in true }.isEmpty)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: JSONEncoder().encode(ledger))
    ledger.finishRecovery(managed: [instance], requiresAttached: true)
    #expect(ledger.needsInventory)
    #expect(!ledger.forget(instance: instance) { _ in Issue.record("Removed a launcher") })
    _ = ledger.record(["notes"], instance: nil)
    ledger.finishRecovery(managed: [instance, "/instances/b"], requiresAttached: true)
    #expect(ledger.needsInventory)
    _ = ledger.record([], instance: "/instances/b")
    ledger.finishRecovery(managed: [instance, "/instances/b"], requiresAttached: true)
    #expect(!ledger.needsInventory)
    var removed: [String] = []
    #expect(ledger.forget(instance: instance) { removed.append($0) })
    #expect(removed == ["notes"])
  }

  @Test func releaseBuildsResumeWithoutAnExternalEngine() {
    var ledger = LauncherLedger(rebuilding: true)
    _ = ledger.record(["notes"], instance: instance)
    _ = ledger.record([], instance: instance)
    ledger.finishRecovery(managed: [instance], requiresAttached: false)
    #expect(!ledger.needsInventory)
    let step = ledger.record([], instance: instance, confirming: ["notes", "unknown"])
    #expect(step == .remove(["notes"], instance: instance))
    var removed: [String] = []
    ledger.forget(["notes", "unknown"], instance: instance) { removed.append($0) }
    #expect(removed == ["notes"])
  }

  @Test func removingAnInstanceTakesOnlyItsOwnLaunchers() throws {
    var ledger = LauncherLedger()
    let other = "/instances/b"
    _ = ledger.update(["notes", "maps", "chess"], instance: instance)
    _ = ledger.update(["chess"], instance: other)
    ledger.replaceAttached(["maps"])
    var moves: [String] = []
    let done = ledger.forget(instance: instance) { app in
      moves.append(app)
      if app == "maps" { throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(!done)
    #expect(moves.sorted() == ["chess", "maps", "notes"])
    let saved = try JSONEncoder().encode(ledger)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: saved)
    moves = []
    let retried = ledger.forget(instance: instance) { moves.append($0) }
    #expect(retried && moves == ["maps"])
    var expected = LauncherLedger()
    _ = expected.update(["chess"], instance: other)
    expected.replaceAttached(["maps"])
    #expect(ledger == expected)
  }

  @Test func leftoversAreRetriedWithoutAList() throws {
    let other = "/instances/b", kept = "/instances/c"
    var ledger = LauncherLedger()
    _ = ledger.update(["notes", "maps"], instance: instance)
    _ = ledger.update(["chess"], instance: other)
    _ = ledger.update(["notes"], instance: kept)
    ledger.replaceAttached(["maps"])
    func isGone(_ path: String) -> Bool { path != kept }
    // The app opens. One launcher can't be moved yet.
    var moves: [String] = []
    let tried = ledger.retryCleanup(where: isGone) { folder, id in
      moves.append(folder + " " + id)
      if id == "chess" { throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(tried == [instance, other])
    #expect(moves.sorted() == ["/instances/a maps", "/instances/a notes", "/instances/b chess"])
    #expect(ledger.deleted(where: isGone) == [other])
    // The app quits, in another run than the one that failed.
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: JSONEncoder().encode(ledger))
    moves = []
    _ = ledger.retryCleanup(where: isGone) { moves.append($0 + " " + $1) }
    #expect(moves == ["/instances/b chess"])
    var expected = LauncherLedger()
    _ = expected.update(["notes"], instance: kept)
    expected.replaceAttached(["maps"])
    #expect(ledger == expected)
    let nothing = ledger.retryCleanup(where: isGone) { _, _ in Issue.record("Nothing is left") }
    #expect(nothing.isEmpty)
  }

  @Test func anInstanceThatReturnsDuringARetryKeepsTheRest() {
    var ledger = LauncherLedger()
    _ = ledger.update(["maps", "notes"], instance: instance)
    let before = ledger
    var isBack = false
    var moved = 0
    var updated = ledger
    let tried = updated.retryCleanup(where: { _ in !isBack }) { _, _ in
      moved += 1
      isBack = true
    }
    #expect(tried == [instance] && moved == 1)
    // It is back and has listed a new app meanwhile. The copy must not undo that.
    _ = ledger.update(["maps", "notes", "chess"], instance: instance)
    let listed = ledger
    ledger.adopt(tried, from: updated, where: { _ in !isBack })
    #expect(ledger == listed && ledger != before)
    ledger.adopt(tried, from: updated, where: { _ in true })
    #expect(ledger == updated)
  }

  @Test func anotherInstancesAppsNeverKeepOrRemoveALauncher() {
    var ledger = LauncherLedger()
    let other = "/instances/b"
    #expect(ledger.update(["notes", "maps"], instance: instance) == [])
    #expect(ledger.update(["maps", "chess"], instance: other) == [])
    ledger.replaceAttached(["maps"])
    let missing = ledger.update([], instance: instance)
    #expect(missing == ["notes", "maps"])
    var removed: [String] = []
    ledger.forget(missing, instance: instance) { removed.append($0) }
    #expect(removed.sorted() == ["maps", "notes"])
    #expect(ledger.update(["maps", "chess"], instance: other) == [])
  }

  @Test func removalWorkCannotUndoAListFromMeanwhile() {
    var ledger = LauncherLedger()
    let gone = "/instances/gone"
    _ = ledger.update(["maps"], instance: gone)
    var copy = ledger
    _ = ledger.update(["notes"], instance: instance)
    #expect(copy.forget(instance: gone) { _ in })
    ledger.adopt(gone, from: copy)
    #expect(ledger.update([], instance: gone) == [])
    #expect(ledger.update([], instance: instance) == ["notes"])
  }

  @Test func everySpellingOfAnActivityIsTheSameApp() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes/.Main"], instance: instance)
    #expect(ledger.update(["notes/notes.Main"], instance: instance) == [])
    #expect(ledger.update(["notes/Main"], instance: instance) == [])
    #expect(ledger.update([], instance: instance) == ["notes/notes.Main"])
  }

  @Test func onlyAppsMissingFromBothListsCanBeRemoved() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes", "maps", "chess"], instance: instance)
    let first = ledger.record(["chess"], instance: instance)
    #expect(first == .recheck(["notes", "maps"]))
    let second = ledger.record(
      ["notes", "new"], instance: instance, confirming: ["notes", "maps"]
    )
    #expect(second == .remove(["maps"], instance: instance))
    ledger.forget(["maps"], instance: instance) { _ in }
    #expect(ledger.update([], instance: instance) == ["notes", "new", "chess"])
  }

  @Test func aReturningActivityEndsTheCheckEvenIfAnotherDisappears() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes/notes.Main"], instance: instance)
    let first = ledger.record(["notes/notes.Other"], instance: instance)
    #expect(first == .recheck(["notes/notes.Main"]))
    let second = ledger.record(
      ["notes/notes.Main"], instance: instance, confirming: ["notes/notes.Main"]
    )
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
    let missing = ledger.update([], instance: instance)
    var attempts: [String] = []
    ledger.forget(missing, instance: instance) { id in
      attempts.append(id)
      if id == "notes" { throw CocoaError(.fileWriteNoPermission) }
    }
    #expect(attempts.sorted() == ["chess", "maps", "notes"])

    let saved = try JSONEncoder().encode(ledger)
    ledger = try JSONDecoder().decode(LauncherLedger.self, from: saved)
    let retry = ledger.update([], instance: instance)
    #expect(retry == ["notes"])
    attempts.removeAll()
    ledger.forget(retry, instance: instance) { attempts.append($0) }
    #expect(attempts == ["notes"])
    #expect(ledger.update([], instance: instance) == [])
  }

  @Test func anExternalEngineNeverReportsMissingApps() {
    var ledger = LauncherLedger()
    #expect(ledger.record(["notes"], instance: nil) == .done)
    #expect(ledger.record([], instance: nil) == .done)
    #expect(ledger.deleted { _ in true } == [])
  }

  @Test func onlyInstancesThatAreGoneAreLeftOver() {
    var ledger = LauncherLedger()
    _ = ledger.update(["notes"], instance: "/instances/gone")
    _ = ledger.update(["notes"], instance: instance)
    #expect(ledger.deleted { $0 == "/instances/gone" } == ["/instances/gone"])
  }
}
