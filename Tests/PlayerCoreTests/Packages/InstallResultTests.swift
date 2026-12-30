import APKInspector
import AppLaunchers
import Foundation
import Testing

@testable import PlayerCore

@Suite("Installer recovery")
struct InstallResultTests {
  @Test func oneRaisePerAttemptEvenIfTheWindowCloses() {
    var wait = InstallWait()
    #expect(wait.message == nil)
    let first = wait.begin(confirmedPrompt: true, active: true)
    #expect(first == .raise)
    let question = wait.message
    // The guest only reports the first prompt, which can be about the source.
    #expect(question?.contains("may first ask") == true)
    #expect(question?.contains("Emulatte Guest Service") == true)
    #expect(question?.contains("Confirm or cancel the installation") == true)
    wait.window = .closed
    #expect(wait.message?.contains("Reopen Android System") == true)
    wait.window = .minimized
    #expect(wait.message?.contains("Restore Android System") == true)
    wait.window = .covered
    #expect(wait.message?.contains("to the front") == true)
    wait.window = .visible
    #expect(wait.message == question)
    let reopened = wait.begin(confirmedPrompt: true, active: true)
    #expect(reopened == .none)
    let returned = wait.becameActive()
    #expect(returned == .none)
  }

  @Test(arguments: [true, false])
  func inactiveInstallCallsForAttentionOnceAndWaitsForActivation(confirmedPrompt: Bool) {
    var wait = InstallWait()
    let first = wait.begin(confirmedPrompt: confirmedPrompt, active: false)
    #expect(first == .notify)
    let question = wait.message
    if confirmedPrompt {
      #expect(question?.contains("Emulatte Guest Service") == true)
    } else {
      #expect(question?.hasPrefix("Check the Android System window") == true)
    }
    let duplicate = wait.begin(confirmedPrompt: confirmedPrompt, active: false)
    #expect(duplicate == .none)
    let returned = wait.becameActive()
    #expect(returned == .raise)
    #expect(wait.message == question)
    let again = wait.becameActive()
    #expect(again == .none)
    var retry = InstallWait()
    #expect(retry.id != wait.id)
    let stale = retry.becameActive()
    #expect(stale == .none)
  }

  @Test @MainActor func cancelledInstallIgnoresQueuedGameDataProgress() async {
    let attempt = InstallWait()
    let task = Task { @MainActor in }
    #expect(attempt.acceptsProgress(0, after: nil, from: attempt.id, task: task))
    #expect(attempt.acceptsProgress(4, after: 0, from: attempt.id, task: task))
    #expect(!attempt.acceptsProgress(3, after: 4, from: attempt.id, task: task))
    #expect(!attempt.acceptsProgress(4, after: 4, from: attempt.id, task: nil))
    #expect(!InstallWait().acceptsProgress(10, after: nil, from: attempt.id, task: task))

    // Cancel on the main actor before it can process either queued update.
    let queued = Task { @MainActor in
      #expect(!attempt.acceptsProgress(0, after: nil, from: attempt.id, task: task))
      #expect(!attempt.acceptsProgress(10, after: 4, from: attempt.id, task: task))
    }
    task.cancel()
    await queued.value
  }

  @Test func distinguishesRefusalFromAnUncertainOutcome() {
    #expect(InstallResult.locked.message?.hasPrefix("Unlock Android") == true)
    #expect(InstallResult.locked.message?.contains("transfer will start over") == true)
    #expect(!InstallResult.locked.needsCheck)
    #expect(InstallResult.declined.message == "Installation was cancelled in Android.")
    #expect(!InstallResult.declined.needsCheck)
    #expect(InstallResult.cancelled.needsCheck)
    #expect(InstallResult.interrupted.needsCheck)
  }

  @Test func showsOnlyTheInstallerStatus() throws {
    for (status, hint) in [
      ("incompatible", "incompatible"), ("out of storage", "Free up space"),
      ("invalid", "fresh copy"), ("conflict", "conflict"), ("blocked", "blocked"),
      ("timed out", "timed out"), ("aborted", "cancelled in Android"),
    ] {
      for suffix in ["", ":", ": private detail\ninstall aborted: other"] {
        let refusal = InstallResult.rejection("install " + status + suffix)
        let message = try #require(refusal.message)
        #expect(message.contains(hint))
        #expect(!message.contains("private detail"))
        #expect(!refusal.complete)
        #expect(!refusal.needsCheck)
      }
    }
  }

  @Test func ignoresPartialOrEmbeddedInstallerStatuses() {
    for text in [
      "install incompatible build", "install invalidated", "install aborted by policy",
      "install conflict ", "bad: install aborted", "install blocked\n", "install failed (status 99)",
      "INSTALL INCOMPATIBLE", "install failed: install out of storage", "",
    ] {
      #expect(InstallResult.rejection(text).message == InstallResult.rejected.message)
    }
  }

  private func inspectedItems(_ urls: [URL]) throws -> [PackageItem] {
    try PackageArchive.inspectBatch(urls).map { url, result in
      _ = try result.get()
      return PackageItem(url: url, inspection: result, sdk: PackageArchive.guestSDK)
    }
  }

  @Test func checksTheTargetAgainBeforeTransfer() throws {
    let apk = try makeAPK(children: [Node("uses-sdk", [("targetSdkVersion", .int(23))])])
    try withFiles([("old.apk", apk)]) { urls in
      let archive = try PackageArchive(url: urls[0], guestSDK: 33)
      let item = PackageItem(url: urls[0], inspection: .success(archive), sdk: 33)
      #expect(item.canInstall(archive, forSDK: 33))
      #expect(!item.canInstall(archive, forSDK: 37))
    }
  }

  private var bundle: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appending(path: "Fixtures/bundletool-1.18.3/control.apks")
  }

  @Test func anUnreadableArchiveMustBeChosenAgainEvenAfterSwitchingGuests() throws {
    var items = try inspectedItems([bundle])
    let archive = try #require(items[0].archive)
    let id = items[0].id
    #expect(items[0].canInstall(archive, forSDK: PackageArchive.guestSDK))
    let changed = items.recordInstall(.unreadablePackage, for: id)
    #expect(changed == nil)
    #expect(!items[0].result.needsCheck)
    #expect(!items[0].canInstall(archive, forSDK: PackageArchive.guestSDK))
    items.reconnectInstaller(from: UUID(), to: UUID())
    #expect(!items[0].needsInspection(forSDK: 31))
    #expect(items[0].reinspected(forSDK: 31).archive == nil)
    #expect(items[0].failure?.contains("Choose the package") == true)
    let reopened = try inspectedItems([bundle])[0]
    #expect(reopened.id != id)
    #expect(reopened.archive != nil)
  }

  @Test func switchesBundleVariantBeforeAcceptingInstall() throws {
    let url = bundle
    let inspection = try #require(PackageArchive.inspectBatch([url]).first)
    let offline = try inspection.result.get()
    #expect(offline.summary.parts.first?.entryPath == "splits/base-master_2.apk")
    var item = PackageItem(url: url, inspection: inspection.result, sdk: PackageArchive.guestSDK)
    #expect(item.needsInspection(forSDK: 31))
    #expect(!item.canInstall(offline, forSDK: 31))

    item = item.reinspected(forSDK: 31)
    let older = try #require(item.archive)
    #expect(older.summary.parts.first?.entryPath == "splits/base-master.apk")
    #expect(item.canInstall(older, forSDK: 31))
    // The older base also passes the newer guest's minimum SDK check.
    #expect(!item.canInstall(older, forSDK: 35))

    item = item.reinspected(forSDK: 22)
    #expect(item.archive == nil)
    #expect(item.failure != nil)
    #expect(!item.needsInspection(forSDK: 22))
    item = item.reinspected(forSDK: 35)
    let newer = try #require(item.archive)
    #expect(newer.summary.parts.first?.entryPath == "splits/base-master_2.apk")
    #expect(!item.canInstall(older, forSDK: 35))
    #expect(item.canInstall(newer, forSDK: 35))

    let failed = try #require(PackageArchive.inspectBatch([url], guestSDK: 22).first)
    let unsupported = PackageItem(url: url, inspection: failed.result, sdk: 22)
    #expect(unsupported.failure != nil)
    #expect(unsupported.reinspected(forSDK: 31).archive?.summary.parts == older.summary.parts)
  }

  @Test func switchingGuestKeepsTheOriginalOpenFile() throws {
    try withFiles([("app.apks", try Data(contentsOf: bundle))]) { urls in
      let item = try #require(try inspectedItems(urls).first)
      let original = try #require(item.archive)
      // A replacement at the same path is a different package.
      try makeAPK().write(to: urls[0], options: .atomic)
      let updated = item.reinspected(forSDK: 31)
      let selected = try #require(updated.archive)
      #expect(selected.summary.packageName == original.summary.packageName)
      #expect(selected.summary.parts.first?.entryPath == "splits/base-master.apk")
      #expect(!updated.canInstall(original, forSDK: 31))
    }
  }

  @Test func switchingGuestRefusesAnEditedBundle() throws {
    try withFiles([("app.apks", try Data(contentsOf: bundle))]) { urls in
      let item = try #require(try inspectedItems(urls).first)
      let file = try FileHandle(forWritingTo: urls[0])
      try file.truncate(atOffset: 1)
      try file.close()
      let changed = item.reinspected(forSDK: 31)
      #expect(changed.archive == nil)
      #expect(changed.failure?.contains("changed after inspection") == true)
    }
  }

  @Test(arguments: [InstallResult.incompatible, .cancelled, .rejected, .unconfirmed])
  func anotherSplitSetKeepsItsFailureDuringAndAfterAnInstall(_ failure: InstallResult) throws {
    let update = try zip([
      ZipFile("base.apk", try makeAPK(version: 8)),
      ZipFile("de.apk", try makeAPK(split: "config.de", version: 8)),
      ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 10)),
    ])
    try withFiles([
      ("fr.apk", try makeAPK(split: "config.fr")),
      ("orphan.apk", try makeAPK("com.example.other", split: "config.fr")),
      ("update.xapk", update), ("base.apk", try makeAPK()),
    ]) { urls in
      var items = PackageArchive.inspectBatch(urls).map {
        PackageItem(url: $0.url, inspection: $0.result, sdk: PackageArchive.guestSDK)
      }
      try #require(items.map(\.url) == [urls[3], urls[1], urls[2]])
      #expect(items[0].archive?.summary.parts.map(\.splitName) == [nil, "config.fr"])
      let active = items[2]
      #expect(active.archive?.summary.parts.map(\.splitName) == [nil, "config.de"])
      #expect(active.archive?.summary.obbBytes == 10)
      items.recordInstall(failure, for: items[0].id)

      items.confirmAPKs(for: active)
      #expect(items[0].result.message == failure.message)
      #expect(items[0].result.needsCheck == failure.needsCheck)
      #expect(items[1].failure == PackageError.noBaseAPK.localizedDescription)
      #expect(!items[2].result.complete)

      items.recordInstall(.installed, for: active.id)
      #expect(items[0].result.message == failure.message)
      #expect(items[0].result.needsCheck == failure.needsCheck)
      #expect(items[1].failure == PackageError.noBaseAPK.localizedDescription)
      #expect(items[2].result.complete)
    }
  }

  @Test func onlyTheConfirmedUpgradeStaysInstalled() throws {
    let upgrade = try zip([
      ZipFile("base.apk", try makeAPK(version: 8)),
      ZipFile("fr.apk", try makeAPK(split: "config.fr", version: 8)),
    ])
    try withFiles([
      ("player.apk", try makeAPK(version: 7)), ("upgrade.apks", upgrade),
      ("other.apk", try makeAPK("com.example.other")),
    ]) { urls in
      var items = try inspectedItems(urls)
      try #require(items.count == 3)
      #expect(items[1].archive?.summary.parts.count == 2)
      let original = items[0].id
      let replacement = items[1].id
      let other = items[2].id
      items.recordInstall(.installed, for: original)
      items.recordInstall(.installed, for: other)
      let rejected = items.recordInstall(.rejected, for: replacement)
      #expect(rejected == nil)
      #expect(items[0].result.complete)
      #expect(!items[1].result.complete)

      let incompatible = items.recordInstall(.rejection("install incompatible: detail"), for: replacement)
      #expect(incompatible == nil)
      #expect(items[0].result.complete)
      #expect(items[1].result.message?.contains("incompatible") == true)
      #expect(!items[1].result.complete)
      #expect(items[2].result.complete)

      let installed = items.recordInstall(.installed, for: replacement)
      #expect(installed == playerPackage)
      #expect(!items[0].result.complete)
      #expect(items[1].result.complete)
      #expect(items[2].result.complete)
    }
  }

  @Test(arguments: [InstallResult.cancelled, .unconfirmed, .declined])
  func aRefreshCanDisproveTheOldReceiptWithoutConfirmingTheUpdate(_ outcome: InstallResult) throws {
    let upgrade = try zip([
      ZipFile("base.apk", try makeAPK(version: 8)),
      ZipFile("fr.apk", try makeAPK(split: "config.fr", version: 8)),
    ])
    let other = "com.example.other"
    try withFiles([
      ("player.apk", try makeAPK(version: 7)), ("upgrade.apks", upgrade),
      ("other.apk", try makeAPK(other)),
    ]) { urls in
      var items = try inspectedItems(urls)
      let previous = items[0].id
      items.recordInstall(.installed, for: previous)
      items.recordInstall(.installed, for: items[2].id)
      items.recordInstall(outcome, for: items[1].id)
      let unrelated = LauncherApp(
        owner: .attached, package: other, activity: ".Main", label: "Other", versionCode: 7)
      func player(_ version: Int64, _ activity: String = ".Main") -> LauncherApp {
        LauncherApp(
          owner: .attached, package: playerPackage, activity: activity, label: "Player",
          versionCode: version)
      }
      for apps in [[player(7)], [player(0)], [player(7), player(8, ".Second")]] {
        let missing = items.reconcileReceipts(with: apps + [unrelated])
        #expect(missing.isEmpty)
        #expect(items[0].result.complete)
        #expect(items[1].result.message == outcome.message)
      }

      var launcherless = items
      let missing = launcherless.reconcileReceipts(with: [unrelated])
      #expect(missing == [playerPackage: previous])
      launcherless.checkReceipt(for: previous, installedVersion: 7)
      #expect(launcherless[0].result.complete)
      launcherless.checkReceipt(for: previous, installedVersion: 8)
      // A second list after cancelling an uninstall still has no launcher.
      let nextRefresh = launcherless.reconcileReceipts(with: [unrelated])
      #expect(nextRefresh.isEmpty)
      let remaining = items.reconcileReceipts(with: [player(8), player(8, ".Second"), unrelated])
      #expect(remaining.isEmpty)
      for refreshed in [items, launcherless] {
        #expect(!refreshed[0].result.complete)
        #expect(refreshed[1].result.message == outcome.message)
        #expect(!refreshed[1].result.complete)
        #expect(refreshed[2].result.complete)
      }
    }
  }

  @Test func anUnreadableUpdateDoesNotInvalidateEarlierGameData() throws {
    let game = try zip([
      ZipFile("base.apk", try makeAPK()),
      ZipFile("Android/obb/\(playerPackage)/main.obb", Data([1])),
      ZipFile("Android/obb/\(playerPackage)/patch.obb", Data([2])),
    ])
    try withFiles([("game.xapk", game), ("update.apk", try makeAPK())]) { urls in
      var items = try inspectedItems(urls)
      let partial = GameDataFailure(
        reason: .cancelled, confirmed: 1, total: 2, file: "patch.obb", copied: ["main.obb"])
      items.recordInstall(.incomplete(partial), for: items[0].id)
      items.recordInstall(.unreadablePackage, for: items[1].id)
      #expect(items[0].lastCopy?.copied == ["main.obb"])
      #expect(items[0].result.gameDataFailure?.confirmed == 1)
      #expect(items[1].archive == nil)
    }
  }

  @Test func aVersionChangeForgetsCopiedFilesButKeepsTheRetryError() throws {
    let archive = try zip([
      ZipFile("base.apk", try makeAPK(version: 7)),
      ZipFile("Android/obb/\(playerPackage)/main.obb", Data([1])),
      ZipFile("Android/obb/\(playerPackage)/patch.obb", Data([2])),
    ])
    try withFiles([("game.xapk", archive)]) { urls in
      var items = try inspectedItems(urls)
      let id = items[0].id
      let partial = GameDataFailure(
        reason: .cancelled, confirmed: 1, total: 2, file: "patch.obb", copied: ["main.obb"])
      items.recordInstall(.incomplete(partial), for: id)
      items.recordInstall(.rejected, for: id)
      items.checkReceipt(for: id, installedVersion: 0)
      #expect(items[0].lastCopy?.copied == ["main.obb"])
      items.checkReceipt(for: id, installedVersion: 8)
      #expect(items[0].lastCopy == nil)
      #expect(items[0].result.message == InstallResult.rejected.message)
    }
  }

  @Test func onlyUnlistedReceiptsNeedAnAndroidLookup() throws {
    let other = "com.example.other"
    try withFiles([
      ("player.apk", try makeAPK()), ("retry.apk", try makeAPK()),
      ("other.apk", try makeAPK(other)),
    ]) { urls in
      var items = try inspectedItems(urls)
      let original = items[0].id
      let retry = items[1].id
      items.recordInstall(.installed, for: original)
      items.recordInstall(.rejected, for: retry)
      items.recordInstall(.installed, for: items[2].id)
      let listed = LauncherApp(owner: .attached, package: other, activity: ".Main", label: "Other")
      let player = LauncherApp(
        owner: .attached, package: playerPackage, activity: ".Main", label: "Player")
      let missing = items.reconcileReceipts(with: [listed])
      #expect(missing == [playerPackage: original])
      let present = items.reconcileReceipts(with: [player, listed])
      #expect(present.isEmpty)

      items.checkReceipt(for: original, installedVersion: nil)
      let remaining = items.reconcileReceipts(with: [listed])
      #expect(remaining.isEmpty)
      #expect(!items[0].result.complete)
      #expect(items[1].result.message == InstallResult.rejected.message)
      #expect(items[2].result.complete)
    }
  }

  @Test func replacingGameDataInvalidatesTheEarlierCopyEvenAtTheSameVersion() throws {
    func game(_ byte: UInt8) throws -> Data {
      try zip([
        ZipFile("base.apk", try makeAPK()),
        ZipFile("Android/obb/\(playerPackage)/main.obb", Data([byte])),
        ZipFile("Android/obb/\(playerPackage)/patch.obb", Data([byte])),
      ])
    }
    try withFiles([("first.xapk", try game(1)), ("second.xapk", try game(2))]) { urls in
      var items = try inspectedItems(urls)
      try #require(items.count == 2)
      let first = items[0].id
      let second = items[1].id
      let interrupted = GameDataFailure(
        reason: .cancelled, confirmed: 1, total: 2, file: "patch.obb", copied: ["main.obb"])
      items.recordInstall(.incomplete(interrupted), for: first)
      items.recordInstall(.rejected, for: first)
      #expect(items[0].lastCopy?.copied == ["main.obb"])
      let missing = items.reconcileReceipts(with: [])
      #expect(missing == [playerPackage: first])

      // The second copy can still be waiting for Android when the first package is viewed.
      for previous in [InstallResult.installed, .incomplete(interrupted)] {
        var copying = items
        copying.recordInstall(previous, for: first)
        copying.confirmAPKs(for: copying[1])
        #expect(!copying[0].result.complete)
        #expect(copying[0].result.message == nil)
        #expect(copying[0].lastCopy == nil)
        #expect(!copying[1].result.complete)
      }

      let installed = items.recordInstall(.incomplete(interrupted), for: second)
      #expect(installed == playerPackage)
      #expect(items[0].lastCopy == nil)
      #expect(items[0].result.message == nil)
      items.checkReceipt(for: first, installedVersion: nil)
      #expect(items[1].lastCopy?.copied == ["main.obb"])
      #expect(!items[1].result.complete)

      items.checkReceipt(for: second, installedVersion: nil)
      #expect(items[1].lastCopy == nil)
      #expect(items[1].result.message == nil)
    }
  }

  @Test func aMissingReplyNeverConfirmsAnInstall() throws {
    for result in [InstallResult.cancelled, .unconfirmed, .interrupted] {
      #expect(!result.complete)
      #expect(result.needsCheck)
      #expect(result.message != nil)
    }
    #expect(!InstallResult.rejected.complete)
    #expect(!InstallResult.rejected.needsCheck)
    #expect(InstallResult.rejected.message?.contains("Android declined") == true)
    #expect(InstallResult.installed.complete)
    #expect(InstallResult.installed.message == nil)
  }

  @Test func disconnectPreservesTheStageButDropsTheReceipt() throws {
    let app = InstallResult.ready.disconnected(installing: true, copyingGameData: false)
    #expect(app.message == InstallResult.interrupted.message)
    let data = InstallResult.ready.disconnected(installing: true, copyingGameData: true)
    #expect(data.message == InstallResult.gameDataInterrupted.message)
    #expect(data.needsCheck)
    let other = InstallResult.installed.disconnected(installing: false, copyingGameData: true)
    #expect(!other.complete)
    #expect(other.message == nil)
  }

  @Test(arguments: [false, true])
  func interruptedInstallStaysWithItsInstance(copyingGameData: Bool) throws {
    let game = try zip([
      ZipFile("base.apk", try makeAPK()),
      ZipFile("Android/obb/\(playerPackage)/main.obb", Data([1])),
    ])
    try withFiles([("game.xapk", game)]) { urls in
      var items = try inspectedItems(urls)
      let archive = try #require(items.first?.archive)
      let first = UUID()
      let second = UUID()
      items[0].result = .ready.disconnected(installing: true, copyingGameData: copyingGameData)
      let message = try #require(items[0].result.message)
      items.reconnectInstaller(from: first, to: first)
      #expect(items[0].result.message == message)
      #expect(items[0].result.needsCheck)

      let switches: [(UUID?, UUID?)] = [(first, second), (first, nil), (nil, second), (nil, nil)]
      for (previous, next) in switches {
        var switched = items
        switched.reconnectInstaller(from: previous, to: next)
        #expect(switched[0].result.message == nil)
        #expect(!switched[0].result.needsCheck)
        #expect(!switched[0].result.complete)
        #expect(switched[0].canInstall(archive, forSDK: PackageArchive.guestSDK))
      }
    }
  }

  @Test func switchingInstancesForgetsReceiptsAndCopiedFiles() throws {
    let game = try zip([
      ZipFile("base.apk", try makeAPK()),
      ZipFile("Android/obb/\(playerPackage)/main.obb", Data([1])),
      ZipFile("Android/obb/\(playerPackage)/patch.obb", Data([2])),
    ])
    try withFiles([("game.xapk", game), ("other.apk", try makeAPK("com.example.other"))]) { urls in
      var items = try inspectedItems(urls)
      let partial = GameDataFailure(
        reason: .cancelled, confirmed: 1, total: 2, file: "patch.obb", copied: ["main.obb"])
      items.recordInstall(.incomplete(partial), for: items[0].id)
      items.recordInstall(.installed, for: items[1].id)
      let previous = items
      items.reconnectInstaller(from: UUID(), to: UUID())
      #expect(previous[0].lastCopy?.copied == ["main.obb"])
      #expect(previous[1].result.complete)
      for i in items.indices {
        #expect(items[i].id == previous[i].id)
        #expect(items[i].archive === previous[i].archive)
        #expect(items[i].lastCopy == nil)
        #expect(items[i].result.message == nil)
        #expect(!items[i].result.complete)
      }
    }
  }

  @Test func partialCopiesKeepTheCountAndNeverPrintTheFileName() throws {
    for reason in [GameDataFailure.Reason.failed, .cancelled, .needsPermission, .needsRestart] {
      let failure = GameDataFailure(
        reason: reason, confirmed: 1, total: 2, file: "/Users/someone/secret.obb",
        copied: ["first.obb"])
      let result = InstallResult.incomplete(failure)
      let message = try #require(result.message)
      #expect(!result.complete)
      #expect(message.contains("1 of 2"))
      #expect(message.contains("reinstalls"))
      #expect(!message.contains("secret"))
      #expect(!message.contains("Users"))
      #expect(result.gameDataFailure?.copied == ["first.obb"])
      let stopped = result.disconnected(installing: false, copyingGameData: false)
      #expect(stopped.gameDataFailure == nil)
      #expect(stopped.message == InstallResult.gameDataInterrupted.message)
    }
  }

  @Test func aFailedRetryDoesNotDenyAnEarlierCopy() throws {
    let failure = GameDataFailure(
      reason: .insufficientSpace(free: 1, needed: 2), confirmed: 0, total: 2, file: nil,
      copied: ["first.obb"])
    let message = try #require(failure.errorDescription)
    #expect(message.contains("Free up space in Android"))
    #expect(!message.contains("No game data was copied."))
    #expect(!message.contains("will be skipped"))
  }
}
