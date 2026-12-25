import Testing

@testable import PlayerCore

@Suite("Installer recovery")
struct InstallResultTests {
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
