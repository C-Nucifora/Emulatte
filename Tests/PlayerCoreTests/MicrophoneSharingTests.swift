import EngineClient
import Foundation
import Testing
import TestSupport

@testable import PlayerCore

/// Holds each answer until the test gives it, like an engine that is busy.
@MainActor
private final class MicrophoneEngine {
  var orders: [Bool] = []
  var answers: [EngineControl.Completion] = []
  var recording: Bool { orders.last == true }

  func send(_ on: Bool, _ answered: @escaping EngineControl.Completion) {
    orders.append(on)
    answers.append(answered)
  }

  func answer(_ index: Int, _ result: Result<Void, EngineError> = .success(())) async {
    answers[index](result)
    // The answer reaches the main actor in a task of its own.
    for _ in 0..<20 { await Task.yield() }
  }
}

@Suite("Microphone sharing")
@MainActor
struct MicrophoneSharingTests {
  private let engine = MicrophoneEngine()

  private func microphone(_ access: CameraAccess = .authorized) -> MicrophoneSharing {
    let microphone = MicrophoneSharing(access: { access }, requestAccess: { true })
    microphone.connect(engine.send)
    return microphone
  }

  @Test func aPauseBeforeTheAnswerLeavesTheEngineOff() async {
    let microphone = microphone()
    #expect(engine.orders.isEmpty)
    microphone.set(true)
    #expect(microphone.busy && !microphone.chosen)
    // Check the pending stop even if a busy runner takes longer than its deadline.
    let stop = ManualDeadline()
    QueueDeadline.$schedule.withValue(stop.schedule) { microphone.setRunning(false) }
    #expect(engine.orders == [true, false])
    #expect(stop.limit == EngineControl.replyTimeout)
    // The answer to the older order must not turn the switch on.
    await engine.answer(0)
    #expect(!microphone.chosen && !microphone.busy)
    #expect(microphone.status == MicrophoneSharing.paused)
    microphone.setRunning(true)
    #expect(!engine.recording)
    #expect(microphone.status == MicrophoneSharing.stopping)
    await engine.answer(1)
    #expect(microphone.status == MicrophoneSharing.off)
  }

  @Test func aChoiceOutlastsAPauseButNotTheSession() async {
    let microphone = microphone()
    microphone.set(true)
    await engine.answer(0)
    #expect(microphone.chosen && !microphone.busy && microphone.status == MicrophoneSharing.on)
    microphone.setRunning(false)
    microphone.setRunning(false)
    #expect(engine.orders == [true, false])
    #expect(microphone.chosen && microphone.status == MicrophoneSharing.willResume)
    microphone.setRunning(true)
    await engine.answer(2)
    #expect(engine.recording && microphone.status == MicrophoneSharing.on)
    // The end of a failed pause asks for what is already so.
    microphone.setRunning(true)
    #expect(engine.orders == [true, false, true])
    microphone.disconnect()
    #expect(!engine.recording && !microphone.chosen)
    microphone.connect(engine.send)
    #expect(!engine.recording && microphone.status == MicrophoneSharing.off)
  }

  @Test(arguments: [false, true]) func theLastOrderBeforeASessionEndsIsOff(answered: Bool) async {
    let microphone = microphone()
    microphone.set(true)
    if answered { await engine.answer(0) }
    microphone.disconnect()
    #expect(engine.orders == [true, false])
    if !answered { await engine.answer(0) }
    #expect(!microphone.chosen && microphone.status == MicrophoneSharing.offline)
    microphone.set(true)
    #expect(engine.orders == [true, false])
  }

  @Test func theSwitchTellsTheTruthWhenTheEngineRefuses() async {
    let microphone = microphone()
    let refusal = EngineError.rejected(command: "microphone", reason: "busy")
    microphone.set(true)
    // Refusal also sends a stop. Its timeout would hide the original message.
    let stop = ManualDeadline()
    await QueueDeadline.$schedule.withValue(stop.schedule) {
      await engine.answer(0, .failure(refusal))
    }
    #expect(stop.limit == EngineControl.replyTimeout)
    #expect(!microphone.chosen && !engine.recording)
    #expect(microphone.status.hasPrefix("Could not turn on the microphone."))
    #expect(!microphone.status.contains("engine") && !microphone.status.contains("busy"))
    microphone.set(true)
    await engine.answer(2)
    microphone.set(false)
    #expect(microphone.status == MicrophoneSharing.stopping)
    await engine.answer(3, .failure(refusal))
    #expect(microphone.status == MicrophoneSharing.stuck)
  }

  @Test(arguments: [false, true], [false, true])
  func aPauseKeepsTheAnswerToAManualStop(accepted: Bool, answeredBeforePause: Bool) async {
    let microphone = microphone()
    microphone.set(true)
    await engine.answer(0)
    microphone.set(false)
    let answer: Result<Void, EngineError> =
      accepted ? .success(()) : .failure(.rejected(command: "microphone off", reason: "busy"))
    if answeredBeforePause { await engine.answer(1, answer) }
    microphone.setRunning(false)
    if !answeredBeforePause { await engine.answer(1, answer) }
    // The request and the confirmation both pause sharing.
    microphone.setRunning(false)
    #expect(microphone.status == (accepted ? MicrophoneSharing.paused : MicrophoneSharing.stuck))
    microphone.setRunning(true)
    #expect(microphone.status == (accepted ? MicrophoneSharing.off : MicrophoneSharing.stuck))
    #expect(!microphone.chosen && engine.orders == [true, false])
  }

  @Test func aSilentStopWarnsUntilTheEngineConfirmsIt() async throws {
    let microphone = microphone()
    microphone.set(true)
    await engine.answer(0)
    let deadline = ManualDeadline()
    QueueDeadline.$schedule.withValue(deadline.schedule) { microphone.set(false) }
    try #require(deadline.limit == EngineControl.replyTimeout)
    #expect(microphone.status == MicrophoneSharing.stopping)
    deadline.fire()
    try await bounded { @MainActor in
      while microphone.status != MicrophoneSharing.stuck {
        try Task.checkCancellation()
        await Task.yield()
      }
    }
    await engine.answer(1)
    #expect(microphone.status == MicrophoneSharing.off)
  }

  @Test func anOldStopCannotOverrideANewerOrder() async {
    let microphone = microphone()
    let deadline = ManualDeadline()
    microphone.set(true)
    await engine.answer(0)
    QueueDeadline.$schedule.withValue(deadline.schedule) { microphone.set(false) }
    microphone.set(true)
    await engine.answer(2)
    deadline.fire()
    await engine.answer(1, .failure(.disconnected))
    #expect(microphone.chosen && microphone.status == MicrophoneSharing.on)
  }

  @Test func aStopOnlyChangesTheSessionThatSentIt() async {
    let microphone = microphone()
    microphone.set(true)
    await engine.answer(0)
    microphone.disconnect()
    let next = MicrophoneEngine()
    microphone.connect(next.send)
    await engine.answer(1, .failure(.rejected(command: "microphone off", reason: "busy")))
    #expect(!microphone.chosen && microphone.status == MicrophoneSharing.off)
    #expect(next.orders.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func anEngineThatNeverAnswersEndsWithTheOrderToStop() async {
    let microphone = MicrophoneSharing(
      access: { .authorized }, requestAccess: { true }, timeout: .milliseconds(20))
    microphone.connect(engine.send)
    // The engine can miss both deadlines before the test runs again.
    // Hold the stop deadline until we've checked the first failure.
    let stop = ManualDeadline()
    QueueDeadline.$schedule.withValue(stop.schedule) { microphone.set(true) }
    while microphone.busy, !Task.isCancelled { await Task.yield() }
    #expect(engine.orders == [true, false])
    #expect(!microphone.chosen && microphone.status.contains("did not answer"))
    #expect(stop.limit == .milliseconds(20))
    stop.fire()
    while microphone.status != MicrophoneSharing.stuck, !Task.isCancelled { await Task.yield() }
    #expect(microphone.status == MicrophoneSharing.stuck)
  }

  @Test func aCurrentGrantStartsSharing() async throws {
    var access = CameraAccess.undetermined
    let microphone = MicrophoneSharing(
      access: { access },
      requestAccess: {
        access = .authorized
        return true
      })
    microphone.connect(engine.send)
    microphone.set(true)
    let engine = engine
    try await bounded { @MainActor in
      while engine.orders.isEmpty && microphone.busy {
        try Task.checkCancellation()
        await Task.yield()
      }
    }
    try #require(engine.orders == [true])
    await engine.answer(0)
    #expect(microphone.chosen && !microphone.busy)
    #expect(microphone.status == MicrophoneSharing.on)
  }

  @Test func aRevokedGrantCannotHideAnUnconfirmedStop() async throws {
    var access = CameraAccess.authorized
    let microphone = MicrophoneSharing(
      access: { access },
      requestAccess: {
        // Access changed in Settings before the prompt's grant arrived.
        access = .denied
        return true
      })
    microphone.connect(engine.send)
    microphone.set(true)
    await engine.answer(0)
    let deadline = ManualDeadline()
    QueueDeadline.$schedule.withValue(deadline.schedule) { microphone.set(false) }
    access = .undetermined
    microphone.set(true)
    deadline.fire()
    let warning = MicrophoneSharing.stuck
    try await bounded { @MainActor in
      while engine.orders.count == 2, microphone.busy || microphone.status != warning {
        try Task.checkCancellation()
        await Task.yield()
      }
    }
    #expect(engine.orders == [true, false])
    #expect(!microphone.chosen && !microphone.busy)
    #expect(microphone.status == warning)
    await engine.answer(1)
    #expect(microphone.status == MicrophoneSharing.denied)
  }

  @Test func permissionIsAskedForOnceAndCanBeWithdrawn() async {
    var access = CameraAccess.undetermined
    let (prompts, answer) = AsyncStream.makeStream(of: Bool.self)
    let microphone = MicrophoneSharing(
      access: { access },
      requestAccess: {
        for await granted in prompts { return granted }
        return false
      })
    microphone.connect(engine.send)
    microphone.set(true)
    #expect(microphone.busy && engine.orders.isEmpty)
    // Android paused while the prompt was open.
    microphone.setRunning(false)
    access = .authorized
    answer.yield(true)
    for _ in 0..<20 { await Task.yield() }
    #expect(engine.orders.isEmpty && !microphone.busy)

    microphone.setRunning(true)
    microphone.set(true)
    await engine.answer(0)
    access = .denied
    microphone.refresh()
    #expect(!engine.recording && !microphone.chosen)
    #expect(microphone.status == MicrophoneSharing.denied)
  }
}
