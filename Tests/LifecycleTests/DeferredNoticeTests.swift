import Lifecycle
import Testing

@Suite("A notice that waits for its window", .timeLimit(.minutes(1)))
@MainActor
struct DeferredNoticeTests {
  @MainActor private final class Window {
    var isBusy = true
    var isGone = false
    var looks = 0
    var shown = 0

    func post(_ notice: DeferredNotice) {
      notice.post(
        lookingEvery: .milliseconds(1),
        isBusy: {
          self.looks += 1
          return self.isBusy
        }, isGone: { self.isGone }, show: { self.shown += 1 })
    }
    func look(_ times: Int = 5) async throws {
      let start = looks
      while looks < start + times, shown == 0 { try await Task.sleep(for: .milliseconds(1)) }
    }
    /// Long enough for many looks, if anybody still looks.
    func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }
  }

  @Test func itAppearsOnceTheOtherSheetHasClosed() async throws {
    let window = Window()
    let notice = DeferredNotice()
    window.post(notice)
    try await window.look()
    #expect(window.shown == 0)
    window.isBusy = false
    while window.shown == 0 { try await Task.sleep(for: .milliseconds(1)) }
    try await window.settle()
    #expect(window.shown == 1)
  }

  @Test func nothingAppearsWithoutTheWindow() async throws {
    let window = Window()
    let notice = DeferredNotice()
    window.post(notice)
    try await window.look()
    // Closing the window takes its sheet along.
    window.isGone = true
    window.isBusy = false
    try await window.settle()
    #expect(window.shown == 0)
  }

  @Test func aSecondRequestDropsIt() async throws {
    let window = Window()
    let notice = DeferredNotice()
    window.post(notice)
    try await window.look()
    notice.drop()
    window.isBusy = false
    try await window.settle()
    #expect(window.shown == 0)
    // That request can end the same way, with one notice of its own.
    window.isBusy = true
    window.post(notice)
    window.post(notice)
    window.isBusy = false
    while window.shown == 0 { try await Task.sleep(for: .milliseconds(1)) }
    try await window.settle()
    #expect(window.shown == 1)
  }

  @Test func itNeverGetsBetweenTwoSheets() async throws {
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
    while shownAfter == 0 { try await Task.sleep(for: .milliseconds(1)) }
    #expect(shownAfter == busy.count)
  }
}
