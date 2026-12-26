import Testing

@testable import PlayerCore

@Suite("Engine boot failures")
struct BootFailureTests {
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
