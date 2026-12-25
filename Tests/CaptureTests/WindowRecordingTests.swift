import Testing

@testable import WindowCapture

@MainActor
@Suite("Recording a window")
struct WindowRecordingTests {
  private let recording = WindowRecording()

  @Test func startIsUnavailableWhileAndroidIsPaused() {
    recording.setPaused(true, at: 4)
    #expect(recording.begin() == nil)
    recording.setPaused(false, at: 10)
    #expect(recording.begin() != nil)
  }

  @Test(arguments: [false, true])
  func aLateFileCannotStartAfterStopOrPause(pause: Bool) throws {
    let first = try #require(recording.begin())
    #expect(first.isOpening && recording.begin() == nil)
    #expect(!first.takeFrame(initial: false))
    if pause {
      recording.setPaused(true, at: 1)
      recording.setPaused(false, at: 2)
    } else {
      recording.stop()
    }
    let next = try #require(recording.begin())
    #expect(!first.isOpening && !recording.start(first, at: 3))
    #expect(recording.start(next, at: 4))
    #expect(!recording.start(next, at: 5))
    #expect(recording.since == 4)
  }

  @Test(arguments: [false, true])
  func aLateStillAndFramesQueuedBeforeStopAreIgnored(stillFirst: Bool) throws {
    let request = try #require(recording.begin())
    #expect(recording.start(request, at: 0))
    #expect(request.takeFrame(initial: stillFirst))
    #expect(!request.takeFrame(initial: true))
    #expect(request.takeFrame(initial: false))
    recording.stop()
    #expect(recording.since == nil)
    #expect(!request.takeFrame(initial: false))
    #expect(!request.takeFrame(initial: true))
  }

  @Test func theClockLeavesOutPausesAndStopStillWorksWhilePaused() throws {
    let request = try #require(recording.begin())
    #expect(recording.start(request, at: 10))
    recording.setPaused(true, at: 13)
    recording.setPaused(true, at: 14)
    recording.setPaused(false, at: 20)
    recording.setPaused(false, at: 21)
    #expect(recording.since == 17)
    recording.setPaused(true, at: 22)
    recording.stop()
    #expect(recording.request == nil && recording.begin() == nil)
  }
}
