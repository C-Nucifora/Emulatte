import EngineClient
import Foundation
import Testing

@testable import PlayerCore

@Suite("Engine boot failures")
struct BootFailureTests {
  @Test func packagedConnectionErrorsKeepTechnicalDetailsOutOfAlerts() {
    let failures: [EngineError] = [
      .invalidCommand("detail"), .socketPathTooLong("detail"), .cannotConnect(path: "detail", code: 1),
      .untrustedPeer, .rejected(command: "detail", reason: "detail"), .protocolViolation(line: "detail"),
      .disconnected, .transport(code: 1), .noReply(command: "detail"), .closed,
    ]
    for failure in failures {
      let text = BootFailure.connection(failure, labels: .packaged)
      #expect(!text.contains("engine") && !text.contains("detail"))
      #expect(text.contains("start"))
      let shutdown = BootFailure.connection(failure, labels: .packaged, stopping: true)
      #expect(!shutdown.contains("engine") && !shutdown.contains("detail"))
      #expect(!shutdown.localizedCaseInsensitiveContains("start"))
      let development = RuntimeLabels(development: true)
      #expect(BootFailure.connection(failure, labels: development) == failure.localizedDescription)
    }
    #expect(BootFailure.connection(PlayerError("Keep this."), labels: .packaged) == "Keep this.")
    // One that the app can explain keeps its own sentence.
    let refused = EngineError.connectionRefused(result: 5)
    #expect(
      BootFailure.connection(refused, labels: .packaged)
        == "This window is no longer connected to Android. Quit this app and open it again.")
  }

  @Test func imageRefusalsUseTheWordAndIgnoreTheReason() throws {
    let messages = [
      "no-key": "Reinstall Emulatte", "missing": "missing", "malformed": "Update Emulatte",
      "unsigned": "unsigned", "key": "can’t verify", "signature": "damaged",
      "flags": "disables verification", "hash": "damaged", "rollback": "Android update",
    ]
    for (word, hint) in messages {
      let line = "error: verified boot: boot: \(word): detail: unknown"
      let message = try #require(BootFailure.message(status: 78, lastError: line, wasRunning: false))
      #expect(message.contains(hint))
      #expect(!message.contains("detail"))
      if ["missing", "unsigned", "signature", "hash", "flags"].contains(word) {
        #expect(message.contains("Restore the whole instance from a backup."))
        #expect(message.contains(RuntimeLabels.startFresh))
      } else if word == "rollback" {
        #expect(message.contains("The update keeps your apps and data."))
      }
    }
    for line in [
      nil, "error: other", "error: verified boot: boot: future: reason",
      "noise: verified boot: boot: hash: reason", "error: verified boot: boot: hash",
    ] {
      let message = try #require(BootFailure.message(status: 78, lastError: line, wasRunning: false))
      #expect(message.contains("failed verification"))
    }
  }

  @Test func onlyDevelopmentBuildsOfferAKeyChoice() throws {
    for word in ["no-key", "key", "unsigned", "future"] {
      let failure = EngineRefusal(status: 78, subject: "verified boot", word: word)
      let packaged = try #require(BootFailure.message(failure, wasRunning: false))
      for unavailable in ["public key", "avo-vmm", "avbtool", "in Runtime"] {
        #expect(!packaged.contains(unavailable))
      }
      let development = try #require(BootFailure.message(failure, wasRunning: false, canChooseKey: true))
      if word == "key" || word == "no-key" {
        #expect(development.contains("Android Runtime"))
        #expect(development.contains("public key"))
      }
    }
  }

  @Test func damagedBlocksAndDiskStateFailuresHaveSeparateRecoverySteps() throws {
    let line = "error: verified boot: super: hash: changed"
    let damage = try #require(BootFailure.message(status: 78, lastError: line, wasRunning: true))
    #expect(damage.contains("damaged block"))
    let state = try #require(BootFailure.message(status: 79, lastError: nil, wasRunning: false))
    #expect(state.contains("copy of Emulatte"))
    #expect(state.contains("backup"))
    #expect(BootFailure.message(status: 77, lastError: line, wasRunning: true) == nil)
  }
}
