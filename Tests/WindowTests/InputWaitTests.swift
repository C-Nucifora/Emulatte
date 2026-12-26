import Testing

@testable import PlayerWindows

struct InputWaitTests {
  private let start = ContinuousClock.now

  private func showing(
    _ wait: inout InputWait, at time: ContinuousClock.Instant,
    visible: Bool = true, picture: Bool = true, ready: Bool = false
  ) -> Bool {
    wait.update(visible: visible, hasPicture: picture, inputReady: ready, now: time)
  }

  @Test func uncoverStartsTheDelayBeforeTheLayoutArrives() {
    var wait = InputWait()
    #expect(!showing(&wait, at: start, visible: false))
    #expect(wait.deadline == nil)
    let uncovered = start + .seconds(2)
    #expect(!showing(&wait, at: uncovered))
    #expect(showing(&wait, at: uncovered + InputWait.delay))
    #expect(!showing(&wait, at: uncovered + .seconds(1), ready: true))
    #expect(wait.deadline == nil)
  }

  @Test func changingSpacesCancelsTheOldDeadline() {
    var wait = InputWait()
    #expect(!showing(&wait, at: start))
    #expect(!showing(&wait, at: start + .milliseconds(20), visible: false))
    let back = start + .seconds(10)
    #expect(!showing(&wait, at: back))
    #expect(wait.deadline == back + InputWait.delay)
    #expect(showing(&wait, at: back + InputWait.delay))
  }

  @Test func aSecondResizeDoesNotPostponeTheMessage() {
    var wait = InputWait()
    #expect(!showing(&wait, at: start, ready: true))
    let layout = start + .seconds(1)
    #expect(!showing(&wait, at: layout))
    let deadline = layout + InputWait.delay
    #expect(!showing(&wait, at: deadline - .milliseconds(1)))
    #expect(showing(&wait, at: deadline))
    #expect(!showing(&wait, at: deadline, picture: false))
    #expect(wait.deadline == nil)
  }

  @Test func firstLaunchAndFastPresentationNeverShowTheMessage() {
    var wait = InputWait()
    #expect(!showing(&wait, at: start, picture: false))
    #expect(wait.deadline == nil)
    #expect(!showing(&wait, at: start))
    #expect(!showing(&wait, at: start + .milliseconds(17), ready: true))
    #expect(wait.deadline == nil)
    #expect(!showing(&wait, at: start + InputWait.delay, ready: true))
  }
}
