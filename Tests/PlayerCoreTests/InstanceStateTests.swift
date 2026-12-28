import EngineClient
import Testing

@testable import PlayerCore

@Suite("What the engine says about an instance")
struct InstanceStateTests {
  static let a91b = String(repeating: "a91b", count: 16)
  static let other = String(repeating: "5f2c", count: 16)
  static let key = String(repeating: "87ce", count: 16)
  static let vbmeta = String(repeating: "77aa", count: 16)

  static func confirmed(
    _ current: Int = 1, label: String = a91b, patch: String = "2026-12-05", rollback: Int = 1_796_428_801,
    clone: String = "yes"
  ) -> String {
    "state=confirmed current=\(current) label=\(label) vbmeta=\(vbmeta) android=17 "
      + "patch-system=\(patch) patch-vendor=\(patch) patch-boot=\(patch) rollback=\(rollback) "
      + "boot=green key=\(key) data-size=68719476736 clone=\(clone)"
  }

  static func pending(attempts: Int, current: Int = 2, label: String = other) -> String {
    "state=pending attempts=\(attempts) current=\(current) label=\(label) vbmeta=\(vbmeta) android=17 "
      + "patch-system=2027-01-05 patch-vendor=2027-01-05 patch-boot=2027-01-05 "
      + "previous=\(current - 1) previous-label=\(a91b) previous-vbmeta=\(vbmeta) rollback=1796428801 "
      + "boot=green key=\(key) data-size=68719476736 clone=yes"
  }

  @Test func aHeldFlagIsOptionalButMustBeClear() throws {
    #expect(try InstanceState(line: "state=none").held == nil)
    #expect(try InstanceState(line: "state=none held=yes").held == true)
    #expect(try InstanceState(line: "state=none held=no").held == false)
    #expect(throws: InstanceState.Unreadable.self) { try InstanceState(line: "state=none held=maybe") }
  }

  @Test func onlyTheReportedLeftoverNameIsShown() throws {
    let line = "state=damaged reason=leftover-disks"
    for name in ["disks-1", ".disks-27.new", "disks-4294967295"] {
      let state = try InstanceState(line: "\(line) leftover=\(name) held=yes")
      #expect(state.leftover == name && state.held == true)
      let message = try #require(InstanceText.cannotStart(state.kind, leftover: state.leftover))
      #expect(message.contains(name) && message.contains("Show in Finder"))
    }
    let missing = try InstanceState(line: line)
    #expect(missing.leftover == nil)
    let advice = try #require(InstanceText.cannotStart(missing.kind))
    #expect(advice.contains("Leave its disk folders in place") && advice.contains("Show in Finder"))
    for name in ["", "disks-0", "disks-01", "disks-+1", "disks-١", "disks-4294967296",
                 ".disks-1", "disks-1.new", ".disks-1.new/", "../disks-1", "disks-2/ticket",
                 "disks-1 leftover=disks-2"] {
      #expect(throws: InstanceState.Unreadable.self) { try InstanceState(line: "\(line) leftover=\(name)") }
    }
    #expect(throws: InstanceState.Unreadable.self) { try InstanceState(line: "state=none leftover=disks-1") }
  }

  @Test func readsEveryStateOfTheContract() throws {
    let none = try InstanceState(line: "state=none clone=yes\n")
    #expect(none == InstanceState(kind: .none))

    let one = try InstanceState(line: Self.confirmed())
    #expect(one.kind == .confirmed)
    #expect(one.current == .init(number: 1, label: Self.a91b, vbmeta: Self.vbmeta))
    #expect(one.previous == nil && one.attempts == 0)
    #expect(one.android?.version == "17")
    #expect(one.android?.patch == .init(system: "2026-12-05", vendor: "2026-12-05", boot: "2026-12-05"))
    #expect(one.rollback == 1_796_428_801)
    #expect(one.boot == .green(key: Self.key))
    #expect(one.dataSize == 64 << 30)
    #expect(one.canClone)

    let waiting = try InstanceState(line: Self.pending(attempts: 1))
    #expect(waiting.kind == .pending)
    #expect(waiting.attempts == 1)
    #expect(waiting.current?.number == 2 && waiting.current?.label == Self.other)
    #expect(waiting.previous == .init(number: 1, label: Self.a91b, vbmeta: Self.vbmeta))
    #expect(waiting.android?.patch.system == "2027-01-05")

    #expect(try InstanceState(line: "state=old-layout").kind == .oldLayout)
    #expect(try InstanceState(line: "state=new-layout").kind == .newLayout)
    #expect(try InstanceState(line: "state=damaged reason=no-manifest").kind == .damaged(reason: "no-manifest"))
    #expect(try InstanceState(line: "state=damaged").kind == .damaged(reason: nil))
    #expect(try InstanceState(line: "state=frozen later=1").kind == .other("frozen"))
  }

  @Test func aCleanStopAndAnUnusedUpdateAreDifferent() throws {
    let line = Self.pending(attempts: 0)
    #expect(try InstanceState(line: line).started == nil)
    #expect(try InstanceState(line: line + " started=no").started == false)
    #expect(try InstanceState(line: line + " started=yes").started == true)
    for suffix in [" started=", " started=0", " started=no started=yes"] {
      #expect(throws: InstanceState.Unreadable.self) { try InstanceState(line: line + suffix) }
    }
  }

  @Test func ignoresUnknownKeysAndReadsADeveloperInstance() throws {
    let line = "state=confirmed current=3 label=- future=yes boot=orange data-size=1073741824 clone=no"
    let state = try InstanceState(line: line)
    #expect(state.current == .init(number: 3, label: nil, vbmeta: nil))
    #expect(state.boot == .orange)
    #expect(state.android == nil && state.rollback == nil)
    #expect(!state.canClone)
  }

  @Test func onlyACompleteSetOfVerifiedAndroidPropertiesCounts() throws {
    let signed = "state=confirmed current=6 boot=green key=\(Self.key) rollback=42"
    let properties = ["android=17", "patch-system=2026-12-05", "patch-vendor=2026-12-05",
                      "patch-boot=2026-12-05"]
    for missing in properties {
      let partial = properties.filter { $0 != missing }.joined(separator: " ")
      let state = try InstanceState(line: signed + " " + partial)
      #expect(state.android == nil && state.rollback == 42)
    }
    let orange = "state=confirmed current=8 boot=orange rollback=42 " + properties.joined(separator: " ")
    let state = try InstanceState(line: orange)
    #expect(state.android == nil && state.rollback == nil)
  }

  @Test func readsTheLineOfARealDevelopmentInstance() throws {
    let line =
      "state=confirmed current=1 label=remix-3 vbmeta=09966399da0270ce1211f1c37da74fad665bba9d3f8a0cd70b8c5de50ec7b0bd boot=orange data-size=8589934592 clone=yes"
    let state = try InstanceState(line: line)
    #expect(state.kind == .confirmed && state.boot == .orange)
    #expect(state.current?.label == "remix-3" && state.current?.vbmeta?.hasPrefix("0996") == true)
    // Without a key there are no signed properties and no rollback index.
    #expect(state.android == nil && state.rollback == nil)
    #expect(state.dataSize == 8 << 30 && state.canClone)
  }

  @Test func refusesLinesThatMakeNoSense() {
    let lines = [
      "", "confirmed", "current=1", "state=confirmed", "state=confirmed current=1",
      "state=confirmed current=0 boot=orange", "state=confirmed current=one boot=orange",
      "state=confirmed current=1 current=2 boot=orange", "state=confirmed current=1 boot=green",
      "state=confirmed current=1 boot=green key=87ce", "state=confirmed current=1 boot=red",
      "state=confirmed  current=1 boot=orange", "state=confirmed current=1 boot=orange data-size=0",
      "state=confirmed current=1 boot=orange vbmeta=\(Self.vbmeta.uppercased())",
      "state=confirmed current=1 boot=orange android=17 patch-system=2026-12-5 patch-vendor=2026-12-05 patch-boot=2026-12-05",
      "state=pending current=2 boot=orange", "state=pending attempts=1 current=2 previous=2 boot=orange",
      "state=pending current=2 previous=1 boot=orange",
    ]
    for line in lines {
      #expect(throws: InstanceState.Unreadable.self, "\(line)") { try InstanceState(line: line) }
    }
  }

  @Test func findsTheWordInTheLastErrorLine() {
    let boot = EngineRefusal(status: 78, lastError: "error: verified boot: vbmeta: rollback: index 3 is below 5")
    #expect(boot.subject == "verified boot" && boot.word == "rollback")
    #expect(boot.reason == "index 3 is below 5")
    #expect(boot.word(of: "verified boot") == "rollback" && boot.word(of: "update") == nil)

    let space = EngineRefusal(
      status: 80, lastError: "error: update: no-space: needs 5368709120 bytes: 1073741824 are free")
    #expect(space.word(of: "update") == "no-space")
    #expect(space.reason == "needs 5368709120 bytes: 1073741824 are free")
    #expect(EngineRefusal(status: 81, lastError: "error: instance: busy: vm.lock is held").word == "busy")
    #expect(EngineRefusal(status: 82, lastError: "error: android: wipe: recovery asked").word == "wipe")
    #expect(EngineRefusal(status: 80, lastError: "error: update: pending").word == "pending")

    // Exit 79 names the instance's folder and has no word. Other lines have none either.
    for line in [nil, "error: /Users/a/Instances/1: another key", "error: out of memory", "panic"] {
      let refusal = EngineRefusal(status: 79, lastError: line)
      #expect(refusal.subject == nil && refusal.word == nil && refusal.status == 79)
    }
  }

  @Test func aRevertNeedsARecognisedRefusalToRestoreSharing() {
    for (status, line, confirmed) in [
      (78, "error: verified boot: vbmeta: rollback: old key", true),
      (80, "error: update: io: failed", true),
      (81, "error: instance: busy: in use", true),
      (80, "error: update: io", false),
      (80, "error: update: io: ", false),
      (81, "error: instance: busy:  \t", false),
      (80, "error: update: unknown: failed", false),
      (80, "error: instance: busy: in use", false),
      (80, "error: update: ", false),
      (1, "error: update: io: failed", false),
      (-1, "error: update: io: failed", false),
    ] {
      let reply = EngineRefusal(status: Int32(status), lastError: line)
      #expect(reply.confirmsRevertRefusal == confirmed)
    }
  }

  @Test func readsTheAnswerToAConfirm() {
    func answer(_ reason: String) -> ConfirmAnswer {
      ConfirmAnswer(.failure(.rejected(command: "update-confirm 2", reason: reason)))
    }
    #expect(ConfirmAnswer(.success(())) == .confirmed)
    #expect(answer("not saved: No space left on device") == .notSaved(reason: "not saved: No space left on device"))
    #expect(answer("the current disks are 3") == .otherDisks)
    #expect(answer("unknown command") == .refused(reason: "unknown command"))
    for error in [
      EngineError.disconnected, .transport(code: 5), .closed, .protocolViolation(line: "?"),
      .noReply(command: "update-confirm 2"),
    ] {
      #expect(ConfirmAnswer(.failure(error)) == .noReply)
    }
  }

  @Test func onlyAnEngineThatChecksTheStartCanRequestAConfirmationRetry() {
    for (reason, answer) in [
      ("Android has not started from these disks yet", ConfirmAnswer.notStarted),
      ("no data milestone", .noDataMilestone), ("no data milestone: waiting", .noDataMilestone),
      ("replaced: private path", .replaced), ("replaced", .replaced),
      ("replaced later", .refused(reason: "replaced later")),
    ] {
      let error = EngineError.rejected(command: "update-confirm 2", reason: reason)
      #expect(ConfirmAnswer(.failure(error)) == .refused(reason: reason))
      #expect(ConfirmAnswer(.failure(error), features: ["instance-held"]) == answer)
    }
  }

  @Test func readsMilestonesAndNothingElse() {
    #expect(BootMilestones(event: "milestone start") == .start)
    #expect(BootMilestones(event: "milestone data") == .data)
    #expect(BootMilestones(event: "milestone boot") == .boot)
    #expect(BootMilestones(event: "milestone unlock") == .unlock)
    for line in ["milestone", "milestone later", "milestone boot ", "gpu active x"] {
      #expect(BootMilestones(event: line) == nil)
    }
  }

  @Test(arguments: [
    "current=0", "previous=0", "data-size=0", "attempts=-1", "rollback=-1",
    "current=one", "attempts=", "started=true", "held=0", "state=none", "current",
  ])
  func rejectsIncompleteOrConflictingPairs(_ field: String) {
    #expect(throws: InstanceState.Unreadable.self) {
      try InstanceState(line: "state=none \(field)")
    }
  }

  @Test(arguments: [0, 1])
  func acceptsFirstTwoValuesForDiskFields(_ offset: Int) throws {
    let size = 1 + offset
    let state = try InstanceState(
      line: "state=confirmed current=\(size) boot=green key=\(Self.key) "
        + "attempts=\(offset) data-size=\(size) rollback=\(offset)")
    #expect(state.current?.number == size && state.dataSize == Int64(size))
    #expect(state.attempts == offset && state.rollback == offset)
  }

  @Test(arguments: ["current=2", "previous=1", "attempts=0", "boot=orange", "state=pending"])
  func pendingNeedsAllDiskFields(_ missing: String) throws {
    let pairs = ["state=pending", "current=2", "previous=1", "attempts=0", "boot=orange"]
    #expect(try InstanceState(line: pairs.joined(separator: " ")).kind == .pending)
    let line = pairs.filter { $0 != missing }.joined(separator: " ")
    #expect(throws: InstanceState.Unreadable.self) { try InstanceState(line: line) }
  }
}
