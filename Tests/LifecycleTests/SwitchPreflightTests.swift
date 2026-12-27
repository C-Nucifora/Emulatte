import Lifecycle
import Testing

@Suite("Checks before a switch")
@MainActor
struct SwitchPreflightTests {
  private struct Refused: Error {}

  /// Runs the checks and records the order of the steps.
  private func run(
    chooses: Bool = true, needsDisk: Bool = true, agreesToDisk: Bool = true, fails: Bool = false,
    agreesToStop: Bool = true, endsDuring: String? = nil
  ) async throws -> (outcome: SwitchPreflight.Outcome, steps: [String]) {
    var steps: [String] = []
    var current = true
    func step(_ name: String) {
      steps.append(name)
      if name == endsDuring { current = false }
    }
    let outcome = try await SwitchPreflight.run(
      isCurrent: { current },
      choose: {
        step("choose")
        return chooses ? "work" : nil
      },
      needsEmptyDisk: { _ in needsDisk },
      agreesToEmptyDisk: {
        step("disk?")
        return agreesToDisk
      },
      prepare: { chosen in
        step("prepare")
        if fails { throw Refused() }
        return chosen + " plan"
      },
      discard: { step("discard \($0)") },
      keep: { plan, chosen in step("keep \(plan) for \(chosen)") },
      agreesToStop: {
        step("stop?")
        return agreesToStop
      })
    return (outcome, steps)
  }

  @Test func theEmptyDiskIsAskedAboutBeforeAnythingIsPrepared() async throws {
    let (outcome, steps) = try await run()
    #expect(outcome == .ready)
    #expect(steps == ["choose", "disk?", "prepare", "keep work plan for work", "stop?"])
  }

  @Test func anInstanceWithDisksAsksNothingAboutThem() async throws {
    let (outcome, steps) = try await run(needsDisk: false)
    #expect(outcome == .ready)
    #expect(!steps.contains("disk?"))
  }

  @Test func cancellingAQuestionAboutTheInstanceEndsTheChecks() async throws {
    let (outcome, steps) = try await run(chooses: false)
    #expect(outcome == .cancelled)
    #expect(steps == ["choose"])
    #expect(try await run(chooses: false, endsDuring: "choose").outcome == .superseded)
  }

  @Test func cancellingTheEmptyDiskPreparesNothing() async throws {
    let (outcome, steps) = try await run(agreesToDisk: false)
    #expect(outcome == .cancelled)
    #expect(steps == ["choose", "disk?"])
  }

  @Test func aFailedCheckNeverAsksToStop() async {
    await #expect(throws: Refused.self) { _ = try await run(fails: true) }
  }

  @Test func cancellingTheStopIsNoStart() async throws {
    let (outcome, steps) = try await run(agreesToStop: false)
    #expect(outcome == .cancelled)
    #expect(steps.last == "stop?")
  }

  @Test(arguments: [
    ("choose", ["choose"]), ("disk?", ["choose", "disk?"]),
    ("prepare", ["choose", "disk?", "prepare", "discard work plan"]),
  ])
  func aSwitchThatEndedDuringAWaitGoesNoFurther(during step: String, steps: [String]) async throws {
    let result = try await run(endsDuring: step)
    #expect(result.outcome == .superseded)
    #expect(result.steps == steps)
  }

  @Test func aSwitchThatEndedDuringTheLastQuestionStopsNothing() async throws {
    #expect(try await run(endsDuring: "stop?").outcome == .superseded)
  }

  @Test(arguments: [true, false])
  func manualStartAsksOnceAboutMissingDisks(accept: Bool) async {
    var questions = 0
    let agreed = await SwitchPreflight.confirmSetup(
      requested: { true },
      enqueue: { show in show() },
      confirm: { questions += 1; return accept })
    #expect(agreed == accept && questions == 1)
  }

  @Test func anAutomaticStartWithoutALauncherNeedsNoRunLoopTurn() async {
    let agreed = await SwitchPreflight.confirmSetup(
      requested: { false },
      enqueue: { _ in Issue.record("A launcher could join before the automatic start finishes"); return nil },
      confirm: { Issue.record("Nobody asked to start"); return true })
    #expect(!agreed)
  }

  @Test(arguments: [true, false])
  func onlyAnUnaskedQuestionCanPassToALateLauncher(accept: Bool) async {
    var waiting = true
    var turns = 0
    var questions = 0
    let agreed = await SwitchPreflight.confirmSetup(
      requested: { waiting },
      enqueue: { show in
        turns += 1
        // The first launcher leaves before the question runs. Another
        // arrives after that check but before the task resumes.
        waiting = turns != 1
        let answer = show()
        waiting = turns < 3
        return answer
      },
      confirm: { questions += 1; return accept })
    #expect(agreed == accept)
    #expect(turns == 2 && questions == 1)
  }

  @Test func leavingBeforeTheQuestionDoesNotApproveADisk() async {
    var waiting = true
    let agreed = await SwitchPreflight.confirmSetup(
      requested: { waiting },
      enqueue: { show in waiting = false; return show() },
      confirm: { Issue.record("The launcher already left"); return true })
    #expect(!agreed)
  }

  @Test func silenceEndsWithAnyAnswer() {
    let start = SuspendingClock.now
    var silence = ManagerSilence(at: start)
    #expect(!silence.isTooLong(at: start + .milliseconds(9_999)))
    #expect(silence.isTooLong(at: start + .seconds(10)))
    silence.heard(at: start + .seconds(12))
    #expect(!silence.isTooLong(at: start + .seconds(21)))
    #expect(silence.isTooLong(at: start + .seconds(22)))
  }
}
