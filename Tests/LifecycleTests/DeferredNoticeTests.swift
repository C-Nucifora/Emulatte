import Testing

@testable import Lifecycle

@Suite("A notice that waits for its window", .timeLimit(.minutes(1)))
@MainActor
struct DeferredNoticeTests {
  @MainActor private final class Window {
    var isBusy = true
    var closings = 0
    var looks = 0
    var shown = 0

    func post(_ notice: DeferredNotice) {
      let closings = closings
      notice.post(
        lookingEvery: .milliseconds(1),
        isBusy: {
          self.looks += 1
          return self.isBusy
        }, isGone: { self.closings != closings }, show: { self.shown += 1 })
    }
    /// Ends too if the notice appears, so that a test can say so.
    func look(_ times: Int = 5) async throws {
      let start = looks
      while looks < start + times, shown == 0 { try await Task.sleep(for: .milliseconds(1)) }
    }
  }

  @Test func itAppearsOnceTheOtherSheetHasClosed() async throws {
    let window = Window()
    let notice = DeferredNotice()
    window.post(notice)
    try await window.look()
    #expect(window.shown == 0)
    window.isBusy = false
    await outcome(of: notice.waiting)
    #expect(window.shown == 1)
  }

  /// The reviewer's case: closed and open again before anybody looked.
  @Test(arguments: [false, true])
  func aWindowThatHasClosedNeverShowsIt(dropped: Bool) async throws {
    let window = Window()
    let notice = DeferredNotice()
    window.post(notice)
    try await window.look()
    let waiting = notice.waiting
    window.closings += 1
    if dropped { notice.drop() }
    window.isBusy = false
    await outcome(of: waiting)
    #expect(window.shown == 0)
  }

  @Test func aSecondRequestDropsIt() async throws {
    let window = Window()
    let notice = DeferredNotice()
    window.post(notice)
    try await window.look()
    let first = notice.waiting
    notice.drop()
    window.isBusy = false
    await outcome(of: first)
    #expect(window.shown == 0)
    // That request can end the same way, with one notice of its own.
    window.isBusy = true
    window.post(notice)
    let second = notice.waiting
    window.post(notice)
    window.isBusy = false
    await outcome(of: second)
    await outcome(of: notice.waiting)
    #expect(window.shown == 1)
  }

  @Test func itDoesNotGetIntoAShortGap() async throws {
    let notice = DeferredNotice()
    var looks = 0
    var shownAfter = 0
    // Free for a single look, then busy again.
    let busy = [true, false, true, true, false, false]
    notice.post(
      lookingEvery: .milliseconds(1),
      isBusy: {
        looks += 1
        return busy[min(looks, busy.count) - 1]
      }, isGone: { false }, show: { shownAfter = looks })
    await outcome(of: notice.waiting)
    #expect(shownAfter == busy.count)
  }
}
