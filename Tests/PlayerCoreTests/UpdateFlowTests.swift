import Foundation
import Testing

@testable import PlayerCore

@Suite("An update that waits for its confirm")
struct UpdateFlowTests {
  typealias Harness = UpdateHarness
  let second = TestRelease.make(2, patch: "2027-01-05")

  @Test func confirmationEndsGoBackEvenWhenCleanupWaits() {
    #expect(UpdateText.notice(.confirmed) == "Android is up to date. You can no longer go back.")
    #expect(UpdateText.notice(.tooLate) ==
      "The update had already finished. You can no longer go back. Android stays on the new version.")
  }

  @Test func restartingLeavesTheReasonForTheRetryVisible() {
    for notice in [UpdateFlow.Notice.startedAgain, .connectionFailed("Bad first reply"),
                   .wentBack(automatic: true, word: nil)] {
      #expect(notice.afterStart == notice)
    }
    #expect(UpdateFlow.Notice.replaced.afterStart == nil)
  }

  @Test func aBadGuestAnswerCountsEvenWhenShutdownSucceeds() {
    var app = Harness()
    _ = app.update(to: second, .hangs)
    app.start()
    for message in ["Bad first reply", "Bad second reply"] {
      let exit = app.engine.stop()
      app.send(.exited(exit, stop: .failure(message), androidRan: true, state: app.engine.state))
      #expect(app.told.last == .connectionFailed(message))
    }
    #expect(app.starts == 2 && app.asked == [.failed(attempts: 2)])
    #expect(app.engine.deleted.isEmpty && !app.engine.running)
  }

  @Test func goBackDuringAFailureStopRunsBeforeAnyRestart() {
    var app = Harness()
    _ = app.update(to: second, .hangs)
    app.start()
    #expect(app.flow.handle(.goBack) == [.stop])
    let exit = app.engine.stop()
    app.send(.exited(exit, stop: .failure("Bad reply"), androidRan: true, state: app.engine.state))
    #expect(app.told == [.wentBack(automatic: false, word: nil)])
    #expect(!app.flow.isGoingBack && app.reverts == 1)
    #expect(app.engine.running && app.engine.state.current?.number == 1)
    let next = app.engine.stop()
    app.send(.exited(next, stop: .requested, androidRan: true, state: app.engine.state))
    #expect(app.reverts == 1 && app.engine.deleted == [2])
  }

  @Test(arguments: [78, 79, 81, 82] as [Int32])
  func aConnectionFailureCannotHideAnEngineRefusal(status: Int32) {
    var app = Harness()
    _ = app.update(to: second, .hangs)
    app.start()
    _ = app.engine.stop()
    let refusal = status == 78
      ? EngineRefusal(status: status, subject: "verified boot", word: "hash")
      : EngineRefusal(status: status, lastError: nil)
    app.send(.exited(refusal, stop: .failure("Bad reply"), androidRan: true, state: app.engine.state))
    #expect(app.starts == 1 && app.reverts == 0 && app.engine.deleted.isEmpty)
    switch status {
    case 78: #expect(app.asked == [.verification] && app.told.isEmpty)
    case 82: #expect(app.asked == [.erase] && app.told.isEmpty)
    default: #expect(app.asked.isEmpty && app.told == [.ownMistake(refusal)])
    }
  }

  @Test func anEarlyConfirmCanSucceedAfterTheEngineCatchesUp() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    for answer in [ConfirmAnswer.notStarted, .noDataMilestone] {
      #expect(app.flow.handle(.confirm(answer, attempt: attempt)) == [.confirmAgain(attempt)])
      #expect(app.flow.handle(.retry(attempt)) == [.confirm(attempt)])
      #expect(app.engine.deleted.isEmpty)
    }
    app.send(.confirm(app.engine.confirm(attempt.current), attempt: attempt))
    #expect(app.told == [.confirmed] && app.engine.deleted == [1])
  }

  @Test func earlyRefusalsChangeTheAdviceAfterAMinuteAndKeepRetrying() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    let early = UpdateFlow.Event.confirm(.notStarted, attempt: attempt)
    let start = ContinuousClock.now
    for seconds in 0..<1000 {
      let now = start + .seconds(seconds)
      #expect(app.flow.handle(early, now: now) == [.confirmAgain(attempt)])
      let stage = app.flow.stage(sinceStart: .seconds(300), now: now)
      #expect(stage == (seconds < 60 ? .confirming : .stillConfirming))
      #expect(app.flow.handle(.retry(attempt)) == [.confirm(attempt)])
    }
    #expect(UpdateText.stage(.stillConfirming).contains("restart Android"))
    app.send(.confirm(app.engine.confirm(attempt.current), attempt: attempt))
    #expect(app.told == [.confirmed] && app.flow.stage(sinceStart: nil) == nil)
  }

  @Test func aMissingDataMilestoneDoesNotRetryForever() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    let missing = UpdateFlow.Event.confirm(.noDataMilestone, attempt: attempt)
    #expect(app.flow.handle(missing) == [.confirmAgain(attempt)])
    #expect(app.flow.handle(.retry(attempt)) == [.confirm(attempt)])
    #expect(app.flow.handle(missing).isEmpty)
    #expect(app.flow.stage(sinceStart: nil) == .cannotConfirm)
    #expect(app.flow.handle(.confirm(.confirmed, attempt: attempt)).isEmpty)
    app.answer(second.android.fingerprint)
    #expect(app.engine.deleted.isEmpty && app.engine.running)
    #expect(UpdateText.stage(.cannotConfirm).contains("kept the previous version"))
    #expect(UpdateText.stage(.cannotConfirm).contains("Restart Android to try again"))
  }

  @Test func aReplacementStopsThisBootWithoutARestartOrARevert() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    app.send(.confirm(.replaced, attempt: attempt))
    #expect(app.told == [.replaced] && !app.engine.running)
    #expect(app.engine.deleted.isEmpty && app.reverts == 0 && app.starts == 1)
    #expect(app.flow.handle(.confirm(.confirmed, attempt: attempt)).isEmpty)
    #expect(app.flow.waiting != nil && app.asked.isEmpty)
  }

  @Test func theServiceAnswerConfirmsTheUpdate() {
    var app = Harness()
    #expect(app.update(to: second) == nil)
    #expect(app.engine.state.kind == .pending && app.engine.state.attempts == 0)
    #expect(app.flow.stage(sinceStart: nil) == .stopped)
    #expect(app.record.waiting == second && app.record.release == TestRelease.make(1))

    app.start()
    #expect(app.told == [.confirmed])
    #expect(app.flow.waiting == nil && app.asked.isEmpty)
    #expect(app.engine.state.kind == .confirmed && app.engine.state.current?.number == 2)
    #expect(app.engine.deleted == [1])
    #expect(app.record.release == second && app.record.waiting == nil)
    #expect(app.confirms == 1)
  }

  @Test func aReleaseRefusedAtItsFirstStartGoesBackByItself() {
    var app = Harness()
    #expect(app.update(to: second, .failsCheck("hash")) == nil)
    app.start()
    // Nobody was asked. The old release runs again, and the app says so afterwards.
    #expect(app.asked.isEmpty)
    #expect(app.told == [.wentBack(automatic: true, word: "hash")])
    #expect(app.engine.state.kind == .confirmed && app.engine.state.current?.number == 1)
    #expect(app.engine.deleted == [2] && app.engine.running && app.starts == 2)
    #expect(app.record.release == TestRelease.make(1) && app.record.waiting == nil)
    #expect(UpdateText.notice(app.told[0]).contains("went back to the previous version"))
  }

  @Test func aDamagedBlockAfterUseDoesNotDiscardAnyChanges() {
    for stoppedBeforeFailure in [false, true] {
      var app = Harness()
      _ = app.update(to: second, .answersAs("unknown"))
      app.start()
      let exit = app.engine.stop()
      if stoppedBeforeFailure {
        app.send(.exited(exit, stop: .requested, androidRan: true, state: app.engine.state))
        app.relaunch()
        #expect(app.engine.state.attempts == 0)
        app.engine.folders[2]?.behaviour = .failsCheck("hash")
        app.start()
      } else {
        let failure = EngineRefusal(status: 78, subject: "verified boot", word: "hash")
        app.send(.exited(failure, stop: nil, androidRan: true, state: app.engine.state))
      }
      #expect(app.reverts == 0 && app.engine.deleted.isEmpty && app.asked == [.verification])
      app.send(.chose(.later))
      #expect(app.engine.state.kind == .pending && app.flow.waiting != nil)
      #expect(app.engine.folders.count == 2)
    }
  }

  @Test func aMissingStateCannotAuthorizeAnAutomaticRevert() {
    var app = Harness()
    _ = app.update(to: second)
    let failure = EngineRefusal(status: 78, subject: "verified boot", word: "hash")
    app.send(.started(UUID()))
    app.send(.exited(failure, stop: nil, androidRan: false, state: nil))
    #expect(app.reverts == 0 && app.engine.deleted.isEmpty && app.asked == [.verification])
  }

  @Test func anAutomaticRevertNeedsEveryCheck() {
    for missing in ["feature", "started", "attempts", "did not run"] {
      var app = Harness()
      app.engine.supportsGuardedRevert = missing != "feature"
      app.engine.reportsStarted = missing != "started"
      _ = app.update(to: second)
      if missing == "attempts" { app.engine.attempts = 1 }
      let failure = EngineRefusal(status: 78, subject: "verified boot", word: "hash")
      app.send(.started(UUID()))
      app.send(.exited(failure, stop: nil, androidRan: missing == "did not run", state: app.engine.state))
      #expect(app.asked == [.verification] && app.reverts == 0, "\(missing)")
      #expect(app.engine.deleted.isEmpty && app.starts == 0)
      app.send(.chose(.goBack))
      #expect(app.reverts == 1 && app.engine.deleted == [2])
    }
    for question in [UpdateFlow.Question.verification, .erase] {
      #expect(UpdateText.question(question, instance: Harness().record).detail.contains(UpdateText.goBackWarning))
    }
  }

  @Test func anEngineRefusalNeverRetriesWithoutTheGuard() {
    var app = Harness()
    _ = app.update(to: second)
    var flow = app.flow
    let failure = EngineRefusal(status: 78, subject: "verified boot", word: "hash")
    let exit = UpdateFlow.Event.exited(failure, stop: nil, androidRan: false, state: app.engine.state)
    #expect(flow.handle(exit) == [.revert(automatic: true)])
    // Another copy used these disks before the engine acquired its lock.
    _ = app.engine.start()
    _ = app.engine.stop()
    let refusal = app.engine.revert(ifUnstarted: 2)
    #expect(refusal?.word == "not-unused" && app.engine.deleted.isEmpty)
    #expect(flow.handle(.reverted(refusal, state: app.engine.state)) == [.ask(.verification)])
    #expect(flow.handle(.chose(.later)).isEmpty)
    #expect(!flow.isGoingBack && flow.waiting?.current == 2)
  }

  @Test func aNewerUpdateCannotInheritARevert() {
    var app = Harness()
    _ = app.update(to: second)
    var flow = app.flow
    let failure = EngineRefusal(status: 78, subject: "verified boot", word: "hash")
    let exit = UpdateFlow.Event.exited(failure, stop: nil, androidRan: false, state: app.engine.state)
    #expect(flow.handle(exit) == [.revert(automatic: true)])
    _ = app.engine.revert()
    _ = app.update(to: TestRelease.make(3))
    let refusal = app.engine.revert(ifUnstarted: 2)
    #expect(flow.handle(.reverted(refusal, state: app.engine.state)) == [.readState])
    #expect(flow.waiting == nil && flow.question == nil)
    #expect(flow.handle(.chose(.goBack)).isEmpty && app.engine.state.current?.number == 3)
  }

  @Test func thePersonSendsAnUpdateBackWhileAndroidWaitsAtItsLock() {
    var app = Harness()
    _ = app.update(to: second, .staysLocked)
    app.start()
    // The service only answers after the first unlock, so nothing confirms.
    #expect(app.confirms == 0 && app.engine.state.kind == .pending)
    #expect(app.flow.stage(sinceStart: .seconds(600)) == .locked)
    #expect(UpdateText.stage(.locked).contains("Unlock Android"))

    app.send(.goBack)
    #expect(app.told == [.wentBack(automatic: false, word: nil)])
    #expect(app.engine.state.kind == .confirmed && app.engine.state.current?.number == 1)
    // Android was running when the person asked, so it runs again.
    #expect(app.engine.running && app.starts == 2)
    #expect(app.record.release == TestRelease.make(1))
  }

  @Test func aCrashAfterSwitchingBackStillReportsSuccess() {
    for automatic in [false, true] {
      var app = Harness()
      _ = app.update(to: second)
      let failure = EngineRefusal(status: 78, subject: "verified boot", word: "hash")
      let event = UpdateFlow.Event.exited(failure, stop: nil, androidRan: false, state: app.engine.state)
      #expect(app.flow.handle(automatic ? event : .goBack) == [.revert(automatic: automatic)])
      var other = app.flow
      _ = app.engine.revert()
      let crash = EngineRefusal(status: -1)
      app.send(.reverted(crash, state: app.engine.state))
      #expect(app.told == [.wentBack(automatic: automatic, word: automatic ? "hash" : nil)])
      #expect(app.engine.running == automatic && app.flow.waiting == nil)

      app.engine.folders[1]?.label = "unrelated"
      #expect(other.handle(.reverted(crash, state: app.engine.state)) == [.tell(.cannotGoBack(crash))])
    }
  }

  @Test func goingBackBeforeTheFirstStartLeavesAndroidStopped() {
    var app = Harness()
    _ = app.update(to: second)
    app.send(.goBack)
    #expect(app.told == [.wentBack(automatic: false, word: nil)])
    #expect(!app.engine.running && app.starts == 0 && app.engine.state.kind == .confirmed)
    // A second request has nothing to go back from.
    app.send(.goBack)
    #expect(app.told.count == 1)
  }

  @Test func anAndroidThatNeverFinishesBootingCanBeSentBack() {
    var app = Harness()
    _ = app.update(to: second, .hangs)
    app.start()
    #expect(app.flow.stage(sinceStart: .seconds(20)) == .booting)
    #expect(app.flow.stage(sinceStart: UpdateFlow.bootPatience + .seconds(1)) == .slow)
    #expect(UpdateText.stage(.slow).contains("5 minutes"))
    app.send(.goBack)
    #expect(app.engine.state.kind == .confirmed && app.engine.state.current?.number == 1)
  }

  @Test func anImageWithoutMilestonesSaysNothingAboutProgress() {
    var app = Harness()
    app.engine.unsavedConfirms = 1_000
    _ = app.update(to: second, .bootsSilently)
    var flow = app.flow
    _ = flow.handle(.started(UUID()))
    #expect(flow.stage(sinceStart: nil) == .starting)
    #expect(flow.stage(sinceStart: .seconds(100_000)) == .starting)
  }

  @Test func aRequestToEraseAsksAtOnce() {
    var app = Harness()
    _ = app.update(to: second, .erases)
    app.start()
    #expect(app.asked == [.erase] && app.told.isEmpty && app.starts == 1)
    #expect(app.engine.state.kind == .pending)
    app.send(.chose(.goBack))
    #expect(app.told == [.wentBack(automatic: false, word: nil)])
    #expect(app.engine.state.current?.number == 1 && app.engine.running)
  }

  @Test func oneFailureStartsAgainAndTheSecondAsks() {
    var app = Harness()
    _ = app.update(to: second, .crashes(70))
    app.start()
    #expect(app.starts == 2 && app.told == [.startedAgain])
    #expect(app.asked == [.failed(attempts: 2)])
    #expect(app.engine.state.attempts == 2)

    // The person tries again with a release that now works.
    app.engine.folders[2]?.behaviour = .boots
    app.send(.chose(.tryAgain))
    #expect(app.starts == 3 && app.told == [.startedAgain, .confirmed])
    #expect(app.engine.state.kind == .confirmed && app.engine.state.current?.number == 2)
  }

  @Test func aFailureBeforeAndroidRunsStartsAgainOnlyOnce() {
    var app = Harness()
    _ = app.update(to: second, .failsEarly(70))
    app.start()
    // `attempts` stays 0 here, so the app's own count stops the loop.
    #expect(app.engine.state.attempts == 0)
    #expect(app.starts == 2 && app.asked == [.failed(attempts: 2)])
    app.send(.chose(.later))
    #expect(app.starts == 2 && app.engine.state.kind == .pending)
  }

  @Test func theAppsOwnMistakesNeverGoBack() {
    for refusal in [
      EngineRefusal(status: 79, lastError: nil),
      EngineRefusal(status: 81, subject: "instance", word: "busy"),
      EngineRefusal(status: 78, subject: "verified boot", word: "no-key"),
    ] {
      var app = Harness()
      _ = app.update(to: second)
      let state = app.engine.state
      app.send(.started(UUID()))
      app.send(.exited(refusal, stop: nil, androidRan: false, state: state))
      #expect(app.told == [.ownMistake(refusal)])
      #expect(app.engine.state.kind == .pending && app.asked.isEmpty && app.starts == 0)
    }
  }

  @Test func anUnidentifiedFailureKeepsBothCopies() {
    for line in [
      nil, "error: update: hash: detail", "error: verified boot: boot: hash",
      "error: verified boot: : hash: detail", "error: verified boot: boot: hash: ",
      "error: verified boot: boot: future: detail",
    ] {
      var app = Harness()
      _ = app.update(to: second)
      let state = app.engine.state
      app.send(.started(UUID()))
      let refusal = EngineRefusal(status: 78, lastError: line)
      app.send(.exited(refusal, stop: nil, androidRan: false, state: state))
      #expect(app.reverts == 0 && app.engine.deleted.isEmpty)
      #expect(app.engine.state.kind == .pending && app.flow.waiting != nil)
      #expect(app.told.map(UpdateText.notice).first?.contains("both versions") == true)
    }
  }

  @Test(arguments: [nil, UpdateFlow.Stop.failure("Lost connection")])
  func aRendererFailureBeforeAndroidRanIsNotTheUpdatesFault(stop: UpdateFlow.Stop?) {
    var app = Harness()
    _ = app.update(to: second)
    let state = app.engine.state
    let failure = EngineRefusal(status: 75, lastError: nil)
    for _ in 0..<2 {
      app.send(.started(UUID()))
      app.send(.exited(failure, stop: stop, androidRan: false, state: state))
      #expect(app.told.isEmpty && app.asked.isEmpty && app.starts == 0)
      #expect(app.flow.waiting != nil && app.reverts == 0)
    }
  }

  @Test func aStopThatSomebodyAskedForLeavesTheUpdateWaiting() {
    var app = Harness()
    _ = app.update(to: second, .staysLocked)
    app.start()
    #expect(app.engine.state.attempts == 1)
    let exit = app.engine.stop()
    app.send(.exited(exit, stop: .requested, androidRan: true, state: app.engine.state))
    #expect(app.engine.state.kind == .pending && app.engine.state.attempts == 0)
    #expect(app.told.isEmpty && app.asked.isEmpty && app.starts == 1)
    #expect(app.flow.stage(sinceStart: nil) == .stopped)
  }

  @Test func whenNeitherReleasePassesItsCheckTheAppSaysSo() {
    var app = Harness()
    _ = app.update(to: second, .failsCheck("hash"))
    app.engine.folders[1]?.behaviour = .failsCheck("hash")
    app.start()
    #expect(app.told == [.neitherRuns])
    #expect(app.engine.state.kind == .pending && app.starts == 1)
    #expect(UpdateText.notice(.neitherRuns).contains("Nothing was erased"))
    // The way back stays on offer.
    #expect(app.flow.waiting != nil && !app.flow.isGoingBack)
  }

  @Test func aRollbackRefusalLeavesTheNewReleaseAndItsRecoveryCopy() {
    for automatic in [false, true] {
      var app = Harness()
      _ = app.update(to: second, automatic ? .failsCheck("hash") : .boots)
      app.engine.folders[1]?.behaviour = .failsCheck("rollback")
      if automatic { app.start() } else { app.send(.goBack) }
      #expect(app.flow.waiting?.previousTooOld == true)
      #expect(app.engine.state.kind == .pending && app.engine.deleted.isEmpty)
      #expect(app.engine.folders.count == 2 && app.reverts == 1)
      #expect(app.record.waiting == second && app.record.release == TestRelease.make(1))
      #expect(!app.flow.isGoingBack)
      app.send(.goBack)
      #expect(app.reverts == 1)
      if automatic {
        #expect(app.told == [.neitherRuns])
      } else {
        #expect(app.told.map(UpdateText.notice) == [UpdateText.previousTooOld])
        app.start()
        #expect(app.confirms == 1 && app.engine.deleted == [1])
      }
    }
    for question in [UpdateFlow.Question.erase, .verification, .failed(attempts: 2)] {
      let record = InstanceRecord(name: "Work")
      let text = UpdateText.question(question, instance: record, previousTooOld: true)
      #expect(text.title.hasPrefix("\u{2068}Work\u{2069} · \(record.id.uuidString.prefix(8))\n"))
      #expect(text.detail.contains("too old") && text.detail.contains("backup"))
      #expect(!text.detail.lowercased().contains("go back"))
    }
  }

  @Test func aConfirmThatCouldNotBeSavedIsSentAgain() {
    var app = Harness()
    app.engine.unsavedConfirms = 2
    _ = app.update(to: second)
    app.start()
    #expect(app.confirms == 3)
    let reason = "not saved: No space left on device"
    #expect(app.told == [.confirmNotSaved(reason: reason), .confirmed])
    #expect(app.engine.state.kind == .confirmed)
  }

  private func beginConfirmation(in app: inout Harness) throws -> UpdateFlow.Attempt {
    _ = app.update(to: second, .staysLocked)
    app.start()
    let attempt = try #require(app.flow.attempt)
    let reply = UpdateFlow.Event.answered(fingerprint: second.android.fingerprint, attempt: attempt)
    #expect(app.flow.handle(reply) == [.confirm(attempt)])
    return attempt
  }

  @Test func aLostReplyAfterConfirmationLeavesNothingToGoBackTo() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    #expect(app.engine.confirm(2) == .confirmed)
    app.send(.confirm(ConfirmAnswer(.failure(.disconnected)), attempt: attempt))

    #expect(app.flow.waiting == nil && app.flow.attempt == nil)
    #expect(app.record.release == second && app.record.waiting == nil)
    #expect(app.told == [.confirmed])
    #expect(app.flow.handle(.goBack).isEmpty)
    #expect(app.engine.running && app.engine.deleted == [1] && app.confirms == 0)
  }

  @Test(arguments: [nil, .noReply, .notSaved(reason: "full")] as [ConfirmAnswer?])
  func anInterruptedConfirmationWaitsForTheSameDisks(answer: ConfirmAnswer?) throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    if let answer { _ = app.flow.handle(.confirm(answer, attempt: attempt)) }
    if case .notSaved = answer {
      #expect(app.flow.handle(.retry(attempt)) == [.confirm(attempt)])
    }
    #expect(app.flow.handle(.retry(attempt)).isEmpty)

    // The engine can exit before its reply or the follow-up read arrives.
    var exiting = app
    #expect(exiting.engine.confirm(attempt.current) == .confirmed)
    var reread = exiting
    reread.read()
    reread.send(.confirm(.confirmed, attempt: attempt))
    reread.read()
    #expect(reread.told == [.confirmed] && !reread.flow.needsExitState)
    let exit = exiting.engine.stop()
    exiting.send(.exited(exit, stop: .requested, androidRan: true, state: exiting.engine.state))
    exiting.read()
    #expect(exiting.told == [.confirmed] && exiting.flow.waiting == nil)
    #expect(exiting.starts == 1 && exiting.reverts == 0)

    // A disk folder can disappear and return while the same engine is running.
    let damaged = InstanceSnapshot(
      folder: app.snapshot.folder, record: app.record,
      state: try InstanceState(line: "state=damaged reason=disks held=yes"),
      engine: app.snapshot.engine, developerEngine: false)
    app.send(.read(damaged))
    #expect(app.flow.attempt == nil && app.flow.needsExitState)
    var saved = app
    #expect(saved.engine.confirm(attempt.current) == .confirmed)
    let stopped = saved.engine.stop()
    saved.send(.exited(stopped, stop: .requested, androidRan: true, state: saved.engine.state))
    #expect(saved.told == [.confirmed] && !saved.flow.needsExitState)
    if answer != .noReply {
      #expect(app.flow.handle(.confirm(.noReply, attempt: attempt)) == [.readState])
      app.send(.read(damaged))
    }
    app.read()
    app.answer(second.android.fingerprint)
    #expect(app.flow.stage(sinceStart: nil) == .unanswered)
    #expect(app.confirms == 0 && app.engine.deleted.isEmpty)
  }

  @Test(arguments: [false, true])
  func aReplyCanBeLostWhileTheReleaseNoteIsMissing(retry: Bool) throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    if retry {
      _ = app.flow.handle(.confirm(.notSaved(reason: "full"), attempt: attempt))
      #expect(app.flow.handle(.retry(attempt)) == [.confirm(attempt)])
    }
    app.record.waiting = nil
    app.read()
    var restored = app
    restored.read(known: [second])
    restored.answer(second.android.fingerprint)
    #expect(restored.confirms == 0 && restored.engine.deleted.isEmpty)
    restored.send(.confirm(.noReply, attempt: attempt))
    #expect(restored.flow.stage(sinceStart: nil) == .unanswered)
    app.send(.confirm(.noReply, attempt: attempt))
    app.read(known: [second])
    app.answer(second.android.fingerprint)
    #expect(app.flow.stage(sinceStart: nil) == .unanswered)
    #expect(app.confirms == 0 && app.engine.deleted.isEmpty)
  }

  @Test func aConfirmationCannotFollowAnotherDiskOrLabel() throws {
    var app = Harness()
    let old = try beginConfirmation(in: &app)
    let current = try #require(app.engine.state.current)
    for disks in [
      InstanceState.Disks(number: current.number, label: "later", vbmeta: nil),
      InstanceState.Disks(number: current.number + 1, label: current.label, vbmeta: nil),
      InstanceState.Disks(number: current.number, label: current.label, vbmeta: "other"),
    ] {
      var changed = app
      let saved = InstanceState(kind: .confirmed, current: disks)
      let exit = changed.engine.stop()
      changed.send(.exited(exit, stop: .requested, androidRan: true, state: saved))
      #expect(changed.told.isEmpty && !changed.flow.needsExitState)

      changed = app
      let pending = InstanceState(kind: .pending, current: disks, previous: app.engine.state.previous)
      changed.send(.read(InstanceSnapshot(
        folder: app.snapshot.folder, record: app.record, state: pending,
        engine: app.snapshot.engine, developerEngine: false)))
      #expect(changed.flow.handle(.confirm(.noReply, attempt: old)).isEmpty)
      #expect(changed.flow.handle(.confirm(.confirmed, attempt: old)).isEmpty)
      #expect(changed.flow.waiting?.confirm == .notSent && changed.told.isEmpty)
    }
  }

  @Test func theManifestResolvesASuccessWithoutAReleaseRecord() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    app.record.waiting = nil
    app.read()
    #expect(app.flow.handle(.confirm(.confirmed, attempt: attempt)) == [.readState])
    app.read(known: [second])
    app.answer(second.android.fingerprint)
    #expect(app.told.isEmpty && app.confirms == 0 && app.engine.deleted.isEmpty)
    #expect(app.engine.confirm(attempt.current) == .confirmed)
    app.read()
    app.read()
    #expect(app.told == [.confirmed] && !app.flow.needsExitState)
  }

  @Test func aRetryThatNeverLeftCanResumeAfterTheRecordReturns() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    app.record.waiting = nil
    app.read()
    app.send(.confirm(.cannotConnect, attempt: attempt))
    app.read(known: [second])
    app.answer(second.android.fingerprint)
    #expect(app.told == [.confirmed] && app.confirms == 1)
  }

  @Test func aLostReplyAloneCannotConfirmOrRevertAnUpdate() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    let lost = UpdateFlow.Event.confirm(.noReply, attempt: attempt)
    #expect(app.flow.handle(lost) == [.readState])
    // If the read fails, the app has no new snapshot to deliver.
    #expect(app.flow.waiting?.confirm == .unanswered && app.flow.attempt == attempt)
    #expect(app.flow.stage(sinceStart: nil) == .unanswered)
    app.answer(second.android.fingerprint)
    #expect(app.flow.handle(lost).isEmpty)
    app.read()
    app.answer(second.android.fingerprint)
    #expect(app.record.waiting == second && app.flow.waiting?.current == 2)
    #expect(app.confirms == 0 && app.told.isEmpty && app.engine.deleted.isEmpty)

    let exit = app.engine.stop()
    app.send(.exited(exit, stop: .requested, androidRan: true, state: app.engine.state))
    #expect(app.flow.handle(lost).isEmpty)
    app.engine.folders[2]?.behaviour = .failsCheck("hash")
    app.start()
    #expect(app.asked == [.verification] && app.reverts == 0 && app.engine.deleted.isEmpty)
  }

  @Test func onlyANewBootCanRetryAnUnansweredConfirmation() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    app.send(.confirm(.noReply, attempt: attempt))
    app.record.waiting = nil
    app.read()
    app.read(known: [second])
    app.answer(second.android.fingerprint)
    #expect(app.confirms == 0 && app.engine.deleted.isEmpty)
    let exit = app.engine.stop()
    app.send(.exited(exit, stop: .requested, androidRan: true, state: app.engine.state))
    app.start()
    app.answer(second.android.fingerprint)
    #expect(app.confirms == 1 && app.told == [.confirmed])
  }

  @Test func aLostRetryReplyCanStillFinishTheUpdate() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    let refused = UpdateFlow.Event.confirm(.notSaved(reason: "full"), attempt: attempt)
    #expect(
      app.flow.handle(refused) == [.tell(.confirmNotSaved(reason: "full")), .confirmAgain(attempt)])
    #expect(app.flow.handle(.retry(attempt)) == [.confirm(attempt)])
    #expect(app.engine.confirm(attempt.current) == .confirmed)
    app.send(.confirm(.noReply, attempt: attempt))
    #expect(app.flow.waiting == nil && app.told == [.confirmed])
    app.read()
    #expect(app.told == [.confirmed])
  }

  @Test func aFailedConnectionCanRetryBecauseNoConfirmWasSent() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    let failed = ConfirmAnswer(.failure(.cannotConnect(path: "/private/socket", code: 2)))
    for _ in 0..<2 {
      #expect(app.flow.handle(.confirm(failed, attempt: attempt)) == [.confirmAgain(attempt)])
      #expect(app.flow.stage(sinceStart: nil) == .unanswered)
      #expect(app.flow.handle(.retry(attempt)) == [.confirm(attempt)])
    }
    app.send(.confirm(app.engine.confirm(attempt.current), attempt: attempt))
    #expect(app.told == [.confirmed] && app.flow.waiting == nil)
  }

  @Test func aStaleReplyAndAnExplicitRefusalDoNotRequestARead() throws {
    var first = Harness()
    let old = try beginConfirmation(in: &first)
    var other = Harness()
    let attempt = try beginConfirmation(in: &other)
    #expect(other.flow.handle(.confirm(.noReply, attempt: old)).isEmpty)
    #expect(other.flow.waiting?.confirm == .sent)
    let refusal = ConfirmAnswer(
      .failure(.rejected(command: "update-confirm 2", reason: "unknown command")))
    #expect(other.flow.handle(.confirm(refusal, attempt: attempt)).isEmpty)
    #expect(other.flow.waiting?.confirm == .refused(reason: "unknown command"))
    #expect(other.flow.stage(sinceStart: nil) == .unanswered)
    other.answer(second.android.fingerprint)
    #expect(other.confirms == 0)
  }

  @Test func aStateReadDuringGoBackLeavesTheDecisionToTheExit() throws {
    var app = Harness()
    let attempt = try beginConfirmation(in: &app)
    #expect(app.engine.confirm(2) == .confirmed)
    #expect(app.flow.handle(.confirm(.noReply, attempt: attempt)) == [.readState])
    #expect(app.flow.handle(.goBack) == [.stop])
    app.read()
    let exit = app.engine.stop()
    app.send(.exited(exit, stop: .requested, androidRan: true, state: app.engine.state))
    #expect(app.told == [.tooLate] && app.engine.running && app.reverts == 0)
  }

  @Test func onlyTheNewFingerprintConfirms() {
    var app = Harness()
    _ = app.update(to: second, .answersAs(TestRelease.make(1).android.fingerprint))
    app.start()
    #expect(app.confirms == 0 && app.engine.state.kind == .pending)
    #expect(app.flow.stage(sinceStart: nil) == .otherRelease(TestRelease.make(1).android.fingerprint))

    var unknown = Harness()
    _ = unknown.update(to: second, .answersAs(TestRelease.make(3).android.fingerprint))
    unknown.start()
    #expect(unknown.confirms == 0 && unknown.engine.deleted.isEmpty)
  }

  @Test func missingOrStaleReleaseNotesKeepBothCopies() {
    for previous in [TestRelease.make(1), nil] {
      for note in [TestRelease.make(3), nil] {
        var app = Harness()
        _ = app.update(to: second)
        app.record.release = previous
        app.record.waiting = note
        app.relaunch()
        #expect(app.flow.waiting?.expected == nil)
        #expect(app.flow.stage(sinceStart: nil) == .unidentified)
        app.start()
        #expect(app.flow.attempt == nil && app.confirms == 0)
        #expect(app.engine.state.kind == .pending && app.engine.deleted.isEmpty)
        #expect(UpdateText.stage(.unidentified).contains("both versions"))
        #expect(!UpdateText.stage(.unidentified).contains("Instance.json"))
        app.send(.goBack)
        #expect(app.engine.state.kind == .confirmed && app.engine.deleted == [2])
      }
    }
  }

  @Test func aMatchingSavedReleaseRecoversTheFingerprint() {
    var app = Harness()
    _ = app.update(to: second)
    app.record.release = nil
    app.record.waiting = TestRelease.make(3)
    app.relaunch(known: [TestRelease.make(3), second])
    #expect(app.record.waiting == second)
    app.start()
    #expect(app.confirms == 1 && app.engine.deleted == [1])

    var moved = Harness()
    _ = moved.update(to: second)
    moved.record.release = second
    moved.record.waiting = nil
    moved.relaunch()
    moved.start()
    #expect(moved.confirms == 1 && moved.record.release == second)
  }

  @Test func contradictoryReleaseNotesNeverAuthorizeConfirmation() {
    var app = Harness()
    _ = app.update(to: second)
    // A note for different images must not authorize a matching guest reply.
    app.record.waiting = TestRelease.make(3, patch: "2027-01-05")
    #expect(app.snapshot.pendingFingerprint == nil)
    // The same label on a release with the wrong signed patch is stale too.
    app.record.waiting = TestRelease.make(2, patch: "2026-11-05")
    #expect(app.snapshot.pendingFingerprint == nil)
    for fingerprint in ["", " ", "unknown", TestRelease.make(1).android.fingerprint] {
      app.record.waiting = .init(
        version: second.version, sequence: second.sequence, identity: second.identity,
        android: .init(
          avbKeySha256: TestRelease.key, fingerprint: fingerprint, rollbackIndex: 1,
          securityPatch: second.android.securityPatch))
      #expect(app.snapshot.pendingFingerprint == nil)
    }
    app.record.release = second
    app.read()
    #expect(app.flow.waiting?.expected == nil)
    app.read(known: [second])
    #expect(app.flow.waiting?.expected == second.android.fingerprint)
  }

  @Test func aLateGuestReplyOrConfirmCannotFinishAnotherBoot() throws {
    var app = Harness()
    _ = app.update(to: second, .staysLocked)
    app.start()
    let old = try #require(app.flow.attempt)
    let answer = UpdateFlow.Event.answered(fingerprint: second.android.fingerprint, attempt: old)
    #expect(app.flow.handle(answer) == [.confirm(old)])
    let failed = UpdateFlow.Event.confirm(.notSaved(reason: "full"), attempt: old)
    #expect(app.flow.handle(failed).contains(.confirmAgain(old)))
    let exit = app.engine.stop()
    app.send(.exited(exit, stop: .requested, androidRan: true, state: app.engine.state))
    app.send(.confirm(.confirmed, attempt: old))
    #expect(app.flow.waiting != nil && app.told.isEmpty)
    app.start()
    let fresh = try #require(app.flow.attempt)
    #expect(old.current == fresh.current && old != fresh)
    app.send(answer)
    app.send(failed)
    app.send(.confirm(.confirmed, attempt: old))
    app.send(.confirm(.confirmed, attempt: fresh))
    #expect(app.confirms == 0 && app.told.isEmpty && app.flow.waiting?.confirm == .notSent)
    #expect(app.flow.handle(.answered(fingerprint: second.android.fingerprint, attempt: fresh)) == [.confirm(fresh)])
    app.send(.confirm(.confirmed, attempt: old))
    #expect(app.flow.waiting?.confirm == .sent && app.told.isEmpty)
    app.send(.confirm(app.engine.confirm(fresh.current), attempt: fresh))
    #expect(app.told == [.confirmed] && app.engine.deleted == [1])
  }

  @Test func losingTheRecordInvalidatesAnOutstandingRetry() throws {
    var app = Harness()
    _ = app.update(to: second, .staysLocked)
    app.start()
    let attempt = try #require(app.flow.attempt)
    #expect(app.flow.handle(.answered(fingerprint: second.android.fingerprint, attempt: attempt)) == [.confirm(attempt)])
    _ = app.flow.handle(.confirm(.notSaved(reason: "full"), attempt: attempt))
    app.record.waiting = nil
    app.read()
    #expect(app.flow.attempt == nil && app.flow.waiting?.confirm == .notSent)
    #expect(app.flow.handle(.retry(attempt)).isEmpty)
    app.send(.answered(fingerprint: second.android.fingerprint, attempt: attempt))
    app.send(.confirm(.confirmed, attempt: attempt))
    #expect(app.engine.deleted.isEmpty && app.told.isEmpty && app.flow.waiting?.expected == nil)
    app.read(known: [second])
    app.answer(second.android.fingerprint)
    #expect(app.confirms == 1 && app.told == [.confirmed])
  }

  @Test func aNewLaunchCarriesOnFromWhatTheEngineSays() {
    // Quit while the update waited.
    var app = Harness()
    _ = app.update(to: second)
    app.relaunch()
    #expect(app.flow.waiting?.current == 2)
    #expect(app.flow.waiting?.expected == second.android.fingerprint)
    app.start()
    #expect(app.told == [.confirmed] && app.record.release == second)

    // Quit after the engine confirmed and before the app wrote its record.
    var late = Harness()
    _ = late.update(to: second)
    _ = late.engine.start()
    _ = late.engine.confirm(2)
    late.relaunch()
    #expect(late.flow.waiting == nil)
    #expect(late.record.release == second && late.record.waiting == nil)

    // Quit after the record named the update and before the engine made it.
    var early = Harness()
    early.record.waiting = second
    early.relaunch()
    #expect(early.flow.waiting == nil)
    #expect(early.record.release == TestRelease.make(1) && early.record.waiting == nil)
  }

  @Test func otherDisksThanExpectedMeanReadingTheStateAgain() throws {
    var app = Harness()
    _ = app.update(to: second)
    var flow = app.flow
    _ = flow.handle(.started(UUID()))
    let attempt = try #require(flow.attempt)
    let reply = UpdateFlow.Event.answered(fingerprint: second.android.fingerprint, attempt: attempt)
    #expect(flow.handle(reply) == [.confirm(attempt)])
    #expect(flow.handle(reply).isEmpty)
    #expect(flow.handle(.confirm(.otherDisks, attempt: attempt)) == [.readState])
  }

  @Test func goingBackFromAConfirmedUpdateIsTooLate() {
    var app = Harness()
    _ = app.update(to: second)
    var flow = app.flow
    let refusal = EngineRefusal(status: 80, subject: "update", word: "not-pending")
    #expect(flow.handle(.goBack) == [.revert(automatic: false)])
    #expect(flow.handle(.reverted(refusal, state: nil)) == [.tell(.tooLate)])
    #expect(flow.waiting == nil)
  }

  @Test func aConfirmationDuringShutdownRestartsTheSameRelease() throws {
    var app = Harness()
    _ = app.update(to: second)
    _ = app.engine.start()
    var flow = app.flow
    _ = flow.handle(.started(UUID()))
    let attempt = try #require(flow.attempt)
    let reply = UpdateFlow.Event.answered(fingerprint: second.android.fingerprint, attempt: attempt)
    #expect(flow.handle(reply) == [.confirm(attempt)])
    #expect(flow.handle(.goBack) == [.stop])
    #expect(app.engine.confirm(2) == .confirmed)
    #expect(flow.handle(.confirm(.confirmed, attempt: attempt)).isEmpty)
    let exit = app.engine.stop()
    let actions = flow.handle(.exited(exit, stop: .requested, androidRan: true, state: app.engine.state))
    #expect(actions == [.tell(.tooLate), .start])
    #expect(!flow.isGoingBack && flow.waiting == nil)
    #expect(app.engine.deleted == [1])
  }

  @Test func aLateRevertOnlyRestartsTheReleaseThatWasRunning() {
    var app = Harness()
    _ = app.update(to: second)
    _ = app.engine.start()
    var flow = app.flow
    _ = flow.handle(.started(UUID()))
    #expect(flow.handle(.goBack) == [.stop])
    #expect(app.engine.confirm(2) == .confirmed)
    let exit = app.engine.stop()
    #expect(flow.handle(.exited(exit, stop: .requested, androidRan: true, state: nil)) == [
      .revert(automatic: false)
    ])
    let refusal = EngineRefusal(status: 80, subject: "update", word: "not-pending")
    var replaced = flow
    #expect(flow.handle(.reverted(refusal, state: app.engine.state)) == [.tell(.tooLate), .start])
    _ = app.update(to: TestRelease.make(3, patch: "2027-03-05"))
    _ = app.engine.start()
    #expect(app.engine.confirm(3) == .confirmed)
    #expect(replaced.handle(.reverted(refusal, state: app.engine.state)) == [.tell(.tooLate)])
    #expect(replaced.waiting == nil && !replaced.isGoingBack)
  }

  @Test func onlyTheEngineKnowsTheNextDiskNumber() throws {
    var engine = FakeEngine()
    let first = TestRelease.make(1)
    #expect(engine.start(Harness.images(first, .failsCheck("hash")))?.status == 78)
    #expect(engine.state.kind == .none)
    #expect(engine.start(Harness.images(first)) == nil)
    let old = try #require(engine.current)
    #expect(old > 1)
    _ = engine.stop()
    #expect(engine.update(Harness.images(second, .failsCheck("signature")))?.status == 78)
    #expect(engine.update(Harness.images(second)) == nil)
    let new = try #require(engine.current)
    #expect(new > old + 1)
    var app = Harness()
    app.engine = engine
    app.read(known: [second])
    app.send(.started(UUID()))
    let attempt = try #require(app.flow.attempt)
    #expect(attempt.current == new)
    let reply = UpdateFlow.Event.answered(fingerprint: second.android.fingerprint, attempt: attempt)
    #expect(app.flow.handle(reply) == [.confirm(attempt)])
    #expect(engine.revert() == nil)
    #expect(engine.update(Harness.images(second)) == nil)
    #expect(try #require(engine.current) > new)
  }

  @Test func anExitCannotSendBackDifferentDisks() {
    var app = Harness()
    _ = app.update(to: second)
    var flow = app.flow
    _ = flow.handle(.started(UUID()))
    let newer = InstanceState(
      kind: .pending, current: .init(number: 9, label: "later", vbmeta: nil),
      previous: .init(number: 7, label: "previous", vbmeta: nil))
    let failure = EngineRefusal(status: 78, subject: "verified boot", word: "hash")
    #expect(flow.handle(.exited(failure, stop: nil, androidRan: false, state: newer)) == [.readState])
    #expect(!flow.isGoingBack && flow.waiting == nil)
  }

  @Test func aMissingBuiltInKeyNeedsTheSameRepairThroughoutAnUpdate() {
    let missing = EngineRefusal(status: 78, subject: "verified boot", word: "no-key")
    for message in [
      UpdateText.explain(update: missing), UpdateText.notice(.ownMistake(missing)),
      UpdateText.notice(.cannotGoBack(missing)),
    ] {
      #expect(message.contains(RuntimeLabels.cannotVerify))
    }
  }

  @Test func unexpectedUpdateFailuresOfferRecoveryBeforeDiagnostics() {
    #expect(UpdateText.notice(.unknownFailure).contains(RuntimeLabels.retryStart))
    for status: Int32 in [-1, 97] {
      let failure = EngineRefusal(status: status)
      let message = UpdateText.explain(update: failure)
      #expect(message.contains("start Android to finish it"))
      #expect(message.contains("check for updates again"))
      #expect(!message.contains("Nothing changed"))
      #expect(message.contains(RuntimeLabels.report))
      #expect(message.contains("status \(status)") == (status >= 0))
      #expect(UpdateText.notice(.cannotGoBack(failure)).contains(RuntimeLabels.restartMac))
    }
  }

  @Test(arguments: [-1, 97] as [Int32])
  func interruptedUpdatesUseTheDisksReadAfterwards(status: Int32) {
    var app = Harness()
    let failure = EngineRefusal(status: status)
    let unchanged = UpdateText.explain(update: failure, after: app.snapshot)
    #expect(unchanged.contains("Check for updates again") && !unchanged.contains("start Android"))
    #expect(app.update(to: second) == nil)
    #expect(UpdateText.explain(update: failure, after: app.snapshot) == UpdateText.stage(.stopped))
    app.record.waiting = nil
    #expect(UpdateText.explain(update: failure, after: app.snapshot) == UpdateText.stage(.unidentified))
  }

  @Test func everyRefusalOfAnUpdateSaysWhatToDo() {
    var app = Harness()
    app.engine.hasSpace = false
    let space = app.update(to: second)
    #expect(space?.word == "no-space" && app.engine.state.kind == .confirmed)
    #expect(app.record.waiting == nil)

    let words = ["no-clone", "no-space", "pending", "not-pending", "older", "developer", "io"]
    var texts = Set(words.map { UpdateText.explain(update: EngineRefusal(status: 80, subject: "update", word: $0)) })
    for word in ["busy", "none", "damaged"] {
      texts.insert(UpdateText.explain(update: EngineRefusal(status: 81, subject: "instance", word: word)))
    }
    texts.insert(UpdateText.explain(update: EngineRefusal(status: 78, subject: "verified boot", word: "hash")))
    texts.insert(UpdateText.explain(update: EngineRefusal(status: 79, lastError: nil)))
    #expect(texts.count == 12)
    for text in texts { #expect(text.hasSuffix(".") && !text.contains("  ")) }
  }

  @Test func theEnginesReasonNeverReachesAPerson() {
    let path = "/Users/pat/Library/Application Support/Emulatte/Instances/6F9619FF"
    let reason = "\(path): needs 5368709120 bytes and 1073741824 are free"
    for (status, subject, word) in [
      (80, "update", "no-space"), (80, "update", "io"), (80, "update", "later"),
      (81, "instance", "busy"), (78, "verified boot", "hash"), (79, "instance", "x"), (83, "x", "y"),
      (-1, "update", "io"), (78, "verified boot", path),
    ] {
      let refusal = EngineRefusal(status: Int32(status), subject: subject, word: word, reason: reason)
      for text in [
        UpdateText.explain(update: refusal), UpdateText.notice(.cannotGoBack(refusal)),
        UpdateText.notice(.ownMistake(refusal)), InstanceText.refusedStart(refusal) ?? "",
      ] {
        #expect(!text.contains("pat") && !text.contains("/Users"), "\(text)")
      }
    }
    let full = EngineRefusal(
      status: 80, subject: "update", word: "no-space", reason: "No space left on device at /Users/91/48")
    #expect(UpdateText.explain(update: full).contains("Free up space"))
    #expect(!UpdateText.explain(update: full).contains("It needs"))
    #expect(!UpdateText.stage(.notSaved(reason: reason)).contains("pat"))
    #expect(!UpdateText.notice(.wentBack(automatic: true, word: path)).contains("pat"))
    #expect(InstanceText.cannotStart(.other(path))?.contains("pat") == false)
    // Show both byte counts in the same units as Finder.
    let space = UpdateText.explain(
      update: EngineRefusal(status: 80, subject: "update", word: "no-space", reason: reason))
    let needed = InstanceStorage.formatted(5 << 30)
    #expect(space.contains("It needs \(needed), and \(InstanceStorage.formatted(1 << 30)) is free."))
    #expect(UpdateText.space("no numbers here") == "" && UpdateText.space(nil) == "")
    for free: Int64 in [0, 4096] {
      let result = UpdateText.space("needs 3221225472 bytes, \(free) free")
      #expect(result == " It needs \(InstanceStorage.formatted(3 << 30)), and \(InstanceStorage.formatted(free)) is free.")
    }
  }
}
