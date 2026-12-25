import Testing

@testable import PlayerCore

@Suite("Engine boot failures")
struct BootFailureTests {
  @Test func imageRefusalsUseTheWordAndIgnoreTheReason() throws {
    let messages = [
      "no-key": "avbtool", "missing": "missing", "malformed": "Update Emulatte",
      "unsigned": "unsigned", "key": "matching public key", "signature": "damaged",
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

  @Test func damagedBlocksAndDiskStateFailuresHaveSeparateRecoverySteps() throws {
    let line = "error: verified boot: super: hash: changed"
    let damage = try #require(BootFailure.message(status: 78, lastError: line, wasRunning: true))
    #expect(damage.contains("damaged block"))
    let state = try #require(BootFailure.message(status: 79, lastError: nil, wasRunning: false))
    #expect(state.contains("original engine"))
    #expect(state.contains("backup"))
    #expect(BootFailure.message(status: 77, lastError: line, wasRunning: true) == nil)
  }
}
