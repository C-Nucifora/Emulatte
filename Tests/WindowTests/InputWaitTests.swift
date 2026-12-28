import Testing

@testable import PlayerWindows

struct InputWaitTests {
  private let start = ContinuousClock.now
  private let retry = "Waiting for Android…\nClick again when the window is ready."

  private func showing(
    _ wait: inout InputWait, at time: ContinuousClock.Instant,
    visible: Bool = true, picture: Bool = true, ready: Bool = false
  ) -> Bool {
    wait.update(visible: visible, active: picture, inputReady: ready, cause: .resize, now: time)
    return wait.showing
  }

  @Test(arguments: InputWait.Reason.allCases)
  func oneAnnouncementAndOneMeasurementPerGap(reason: InputWait.Reason) {
    var wait = InputWait()
    wait.update(visible: true, active: true, inputReady: false, cause: reason, now: start)
    #expect(!wait.announce)
    let deadline = start + InputWait.delay
    #expect(showing(&wait, at: deadline))
    #expect(wait.announce)
    #expect(showing(&wait, at: deadline + .milliseconds(5)))
    #expect(!wait.announce)
    let gap = wait.update(
      visible: true, active: true, inputReady: true, cause: .resize, now: start + .seconds(1))
    #expect(gap?.reason == reason)
    #expect(gap?.duration == .seconds(1))
    #expect(!wait.showing && !wait.announce)
    #expect(wait.reason == nil)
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

  @Test func backgroundWaitAnnouncesOnlyWhenMadeKey() {
    var wait = InputWait()
    wait.update(visible: true, active: true, inputReady: false, cause: .space, key: false, now: start)
    let later = start + .seconds(1)
    wait.update(visible: true, active: true, inputReady: false, cause: .space, key: false, now: later)
    #expect(wait.showing && !wait.announce)
    #expect(showing(&wait, at: later))
    #expect(wait.announce)
    #expect(showing(&wait, at: later))
    #expect(!wait.announce)
  }

  @Test func rejectedClickExplainsTheGapImmediatelyAndOnlyOnce() {
    var wait = InputWait()
    #expect(!showing(&wait, at: start))
    for ms in [20, 50] {
      wait.update(
        visible: true, active: true, inputReady: false, cause: .resize,
        clicked: true, now: start + .milliseconds(ms))
      #expect(wait.showing)
      #expect(wait.message == retry)
      #expect(wait.announce == (ms == 20))
    }
    #expect(showing(&wait, at: start + .milliseconds(60)))
    #expect(!wait.announce)
    let gap = wait.update(
      visible: true, active: true, inputReady: true, cause: .resize, now: start + .milliseconds(80))
    #expect(gap?.rejectedClick == true)
    #expect(gap?.reason == .resize)
    #expect(gap?.duration == .milliseconds(80))
    #expect(wait.message == nil)
    #expect(!showing(&wait, at: start + .milliseconds(90)))
  }

  @Test func aClickCanPrecedeTheUncoverNotification() {
    var wait = InputWait()
    wait.update(
      visible: false, active: true, inputReady: false, cause: .resize, clicked: true, now: start)
    #expect(wait.showing && wait.announce)
    #expect(wait.reason == .uncover)
    #expect(showing(&wait, at: start + .milliseconds(1)))
    #expect(!wait.announce)
    let gap = wait.update(
      visible: true, active: true, inputReady: true, cause: .resize, now: start + .milliseconds(2))
    #expect(gap?.reason == .uncover)
    #expect(gap?.rejectedClick == true)
    #expect(!wait.showing)
  }

  @Test(arguments: [InputWait.Reason.editor, .uncover, .space], [true, false])
  func aRefreshBeforeUncoverDoesNotLoseTheClick(reason: InputWait.Reason, key: Bool) {
    var wait = InputWait()
    wait.hiddenReason = reason
    let speech = "Your click in Plum was ignored. Click again when Android is ready."
    wait.update(
      visible: false, active: true, inputReady: false, cause: .resize, key: key,
      clicked: true, now: start)
    #expect(wait.reason == reason)
    #expect(wait.message == retry)
    #expect(wait.announcement(for: "Plum") == (key ? speech : nil))
    let deadline = start + InputWait.delay
    #expect(showing(&wait, at: deadline, visible: false))
    #expect(wait.announcement(for: "Plum") == (key ? nil : speech))
    #expect(wait.deadline == deadline)
    #expect(showing(&wait, at: deadline + .milliseconds(1)))
    #expect(wait.reason == reason)
    #expect(wait.message == retry)
    #expect(wait.announcement(for: "Plum") == nil)
    #expect(!showing(&wait, at: deadline + .milliseconds(2), visible: false))
    #expect(wait.message == nil)
    #expect(wait.deadline == nil)
  }

  @Test func aClickAfterTheWarningChangesOnlyTheMessage() {
    var wait = InputWait()
    #expect(!showing(&wait, at: start))
    let deadline = start + InputWait.delay
    #expect(showing(&wait, at: deadline))
    #expect(wait.message == "Waiting for Android…")
    #expect(wait.announcement(for: "Plum") ==
      "Waiting for Android. Clicks in Plum are ignored until it's ready.")
    wait.update(
      visible: true, active: true, inputReady: false, cause: .resize, clicked: true,
      now: deadline + .milliseconds(1))
    #expect(wait.message == retry)
    #expect(wait.announcement(for: "Plum") == nil)
    #expect(wait.deadline == deadline)
  }

  @Test func ordinaryResizeDoesNotFlashOrSpeak() {
    var wait = InputWait()
    #expect(!showing(&wait, at: start))
    #expect(!showing(&wait, at: start + .milliseconds(150)))
    #expect(!showing(&wait, at: start + .milliseconds(499)))
    #expect(!wait.announce)
    #expect(!showing(&wait, at: start + .milliseconds(499), ready: true))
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
