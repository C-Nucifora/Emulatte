import ImageStore
import Testing

@testable import PlayerCore

@Suite("Whether a release may update an instance in place")
struct UpdateDecisionTests {
  private let words: Set<String> = [EngineWord.instanceState, EngineWord.updatesInPlace]
  private let running = TestRelease.make(5)

  private func offered(
    _ sequence: Int, patch: String = "2026-12-05", key: String = TestRelease.key, from lowest: Int = 1,
    index: Int = 1, fingerprint: String? = nil, identity: String? = nil
  ) -> ImageRelease {
    ImageRelease(
      version: "\(sequence)", sequence: sequence, identity: identity ?? "images-\(sequence)", hashes: [:],
      android: AndroidFacts(
        avbKeySha256: key,
        fingerprint: fingerprint ?? "emulatte/player/player_arm64:17/TEST/\(sequence):user/release-keys",
        rollbackIndex: index, securityPatch: .init(system: patch, vendor: patch, boot: patch)),
      minimumReplaceableSequence: lowest)
  }

  private func state(
    _ line: String? = nil, patch: String = "2026-12-05", rollback: Int = 1, clone: String = "yes"
  ) throws -> InstanceState {
    try InstanceState(
      line: line
        ?? "state=confirmed current=1 label=images-5 android=17 patch-system=\(patch) "
        + "patch-vendor=\(patch) patch-boot=\(patch) rollback=\(rollback) boot=green "
        + "key=\(TestRelease.key) data-size=1073741824 clone=\(clone)")
  }

  private func decide(
    _ release: ImageRelease, _ state: InstanceState, running: InstanceRecord.Release? = TestRelease.make(5),
    engine: Set<String>? = nil, developer: Bool = false
  ) -> UpdateDecision {
    UpdateDecision.decide(
      offered: release, running: running, state: state, engine: engine ?? words,
      developerEngine: developer)
  }

  @Test func aHeldInstanceDoesNotOfferAnUpdate() throws {
    #expect(UpdateDecision.Refusal.inUse.explanation == InstanceText.inUse)
    let held = try state("state=confirmed current=1 boot=green key=\(TestRelease.key) held=yes")
    let features = words.union([EngineWord.instanceHeld])
    #expect(decide(offered(6), held, engine: features) == .refused(.inUse))
    #expect(decide(offered(6), held) == .inPlace)
    #expect(UpdateDecision.decide(
      offered: offered(6), running: running, state: held, engine: features,
      developerEngine: false, runningHere: true) == .inPlace)
    #expect(decide(offered(6), try state("state=none held=yes"), engine: features) == .refused(.inUse))
  }

  @Test func aNewerReleaseInTheSameChainUpdatesInPlace() throws {
    #expect(decide(offered(6), try state()) == .inPlace)
    #expect(decide(offered(6, patch: "2027-01-05", from: 5), try state()) == .inPlace)
    #expect(decide(offered(5), try state()) == .upToDate)
    // The label decides, also if the app's note is gone.
    #expect(decide(offered(5), try state(), running: nil) == .upToDate)
  }

  @Test func startingFreshExplainsWhatHappensToAppsAndData() {
    for refusal in [UpdateDecision.Refusal.unusable, .developer, .otherKey] {
      #expect(refusal.explanation.contains(RuntimeLabels.startFresh))
    }
    for selected in [false, true] {
      let message = InstanceText.noDisks(hasSelection: selected)
      #expect(message.contains("Set Up Another Android…") == selected)
      #expect(message.contains("It starts without your apps and data."))
    }
  }

  @Test func eachReasonEndsBeforeAnyDownload() throws {
    let confirmed = try state()
    #expect(decide(offered(6), try state(clone: "no")) == .refused(.noClone))
    #expect(decide(offered(6), confirmed, developer: true) == .refused(.developer))
    let orange = try state("state=confirmed current=1 label=images-5 boot=orange data-size=1073741824 clone=yes")
    #expect(decide(offered(6), orange) == .refused(.developer))
    #expect(decide(offered(6, patch: "2026-11-05"), confirmed) == .refused(.older))
    #expect(decide(offered(6, key: String(repeating: "0", count: 64)), confirmed) == .refused(.otherKey))
    #expect(decide(offered(6), confirmed, engine: [EngineWord.instanceState]) == .refused(.engineTooOld))
    #expect(decide(offered(6, from: 6), confirmed) == .refused(.tooFar))
    #expect(decide(offered(4), confirmed) == .refused(.notNewer))
    #expect(decide(offered(5, identity: "other-images"), confirmed) == .refused(.notNewer))
    #expect(decide(offered(6, fingerprint: running.android.fingerprint), confirmed) == .refused(.contradiction))
    #expect(decide(offered(6), confirmed, running: nil) == .refused(.unknownRelease))
  }

  @Test func theEnginesFactsCountMoreThanTheAppsNote() throws {
    // The note says December. The engine read January from the signed images.
    let newer = try state(patch: "2027-01-05")
    #expect(decide(offered(6, patch: "2026-12-05"), newer) == .refused(.older))
    #expect(decide(offered(6, patch: "2027-01-05"), newer) == .inPlace)
    #expect(decide(offered(6, index: 4), try state(rollback: 5)) == .refused(.older))
    #expect(decide(offered(6, index: 5), try state(rollback: 5)) == .inPlace)
    // A lower Android version is older too, whatever the patch level says.
    let android18 = try state(
      "state=confirmed current=1 label=images-5 android=18 patch-system=2026-12-05 patch-vendor=2026-12-05 "
        + "patch-boot=2026-12-05 rollback=1 boot=green key=\(TestRelease.key) clone=yes")
    #expect(decide(offered(6), android18) == .refused(.older))
  }

  @Test func otherStatesAreNotUpdates() throws {
    #expect(decide(offered(6), try state("state=none clone=yes")) == .firstInstall)
    #expect(decide(offered(7), try state(InstanceStateTests.pending(attempts: 0))) == .refused(.pending))
    for line in ["state=old-layout", "state=new-layout", "state=damaged reason=disks", "state=later"] {
      #expect(decide(offered(6), try state(line)) == .refused(.unusable))
    }
  }

  @Test func everyRefusalHasItsOwnExplanation() {
    let all: [UpdateDecision.Refusal] = [
      .pending, .inUse, .unusable, .developer, .otherKey, .unknownRelease, .notNewer, .tooFar, .older,
      .contradiction, .engineTooOld, .noClone,
    ]
    #expect(Set(all.map(\.explanation)).count == all.count)
    #expect(UpdateDecision.Refusal.noClone.explanation.contains("clone"))
    #expect(UpdateDecision.Refusal.developer.explanation.contains("without verification"))
    #expect(UpdateDecision.Refusal.older.explanation.contains("older"))
    #expect(UpdateDecision.Refusal.otherKey.explanation.contains("key"))
  }
}
