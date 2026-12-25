import APKInspector
import Foundation
import Testing

@testable import PlayerCore

@Suite("Installer recovery")
struct InstallResultTests {
  private func inspectedItems(_ urls: [URL]) throws -> [PackageItem] {
    try PackageArchive.inspectBatch(urls).map { url, result in
      var item = PackageItem(url: url)
      item.archive = try result.get()
      return item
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
      items.recordInstall(.rejected, for: replacement)
      #expect(items[0].result.complete)
      #expect(!items[1].result.complete)

      items.recordInstall(.installed, for: replacement)
      #expect(!items[0].result.complete)
      #expect(items[1].result.complete)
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

      items.recordInstall(.incomplete(interrupted), for: second)
      #expect(items[0].lastCopy == nil)
      #expect(items[0].result.message == nil)
      #expect(items[1].lastCopy?.copied == ["main.obb"])
      #expect(!items[1].result.complete)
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
