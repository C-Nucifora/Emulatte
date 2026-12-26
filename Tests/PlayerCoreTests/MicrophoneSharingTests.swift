import EngineClient
import Foundation
import Testing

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
    microphone.setRunning(false)
    #expect(engine.orders == [true, false])
    // The answer to the older order must not turn the switch on.
    await engine.answer(0)
    #expect(!microphone.chosen && !microphone.busy)
    #expect(microphone.status == MicrophoneSharing.paused)
    microphone.setRunning(true)
    #expect(!engine.recording)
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
    await engine.answer(0, .failure(refusal))
    #expect(!microphone.chosen && !engine.recording)
    #expect(microphone.status.hasPrefix("Could not turn on the microphone."))
    #expect(!microphone.status.contains("engine") && !microphone.status.contains("busy"))
    microphone.set(true)
    await engine.answer(2)
    microphone.set(false)
    #expect(microphone.status == MicrophoneSharing.off)
    await engine.answer(3, .failure(refusal))
    #expect(microphone.status == MicrophoneSharing.stuck)
  }

  @Test(.timeLimit(.minutes(1))) func anEngineThatNeverAnswersEndsWithTheOrderToStop() async {
    let microphone = MicrophoneSharing(
      access: { .authorized }, requestAccess: { true }, timeout: .milliseconds(20))
    microphone.connect(engine.send)
    microphone.set(true)
    while microphone.busy, !Task.isCancelled { await Task.yield() }
    #expect(engine.orders == [true, false])
    #expect(!microphone.chosen && microphone.status.contains("did not answer"))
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
