import Testing

@testable import Lifecycle

@Suite("A notice that gives way to failures")
struct WaitingNoticeTests {
  /// The library's error line, as the manager keeps it.
  private struct Library {
    var notice = WaitingNotice()
    var error: String? {
      didSet { if let next = notice.lineChanged(from: oldValue, to: error) { error = next } }
    }
    mutating func report(_ text: String?) { error = notice.report(text, over: error) }
  }

  @Test func aFailureStaysAndTheNoticeFollows() {
    var library = Library()
    library.error = "The disk is full."
    library.report("14 windows")
    #expect(library.error == "The disk is full.")
    library.error = "Android stopped."
    #expect(library.error == "Android stopped.")
    library.error = nil
    #expect(library.error == "14 windows")
    // The person has read it.
    library.error = nil
    #expect(library.error == nil)
    library.error = "The disk is full."
    library.error = nil
    #expect(library.error == nil)
  }

  @Test func aFailureInItsPlaceBringsItBackLater() {
    var library = Library()
    library.report("14 windows")
    #expect(library.error == "14 windows")
    library.error = "The disk is full."
    #expect(library.error == "The disk is full.")
    library.error = nil
    #expect(library.error == "14 windows")
  }

  @Test func goodNewsTakesBackOnlyTheNotice() {
    var library = Library()
    library.report("14 windows")
    library.report("13 windows")
    #expect(library.error == "13 windows")
    library.report(nil)
    #expect(library.error == nil)
    library.error = "The disk is full."
    library.report("14 windows")
    library.report(nil)
    #expect(library.error == "The disk is full.")
    library.error = nil
    #expect(library.error == nil)
  }

  @Test func aClosedNoticeComesBackOnlyWithNews() {
    var library = Library()
    library.report("14 windows")
    library.error = nil
    library.report("14 windows")
    #expect(library.error == nil)
    library.report("13 windows")
    #expect(library.error == "13 windows")
  }

  /// Some failures only show if the line is free, and this one doesn't take it.
  @Test func itIsKnownFromAFailure() {
    var library = Library()
    library.report("14 windows")
    #expect(library.notice.isShown(as: library.error))
    library.error = "The disk is full."
    #expect(!library.notice.isShown(as: library.error))
    #expect(!WaitingNotice().isShown(as: nil))
  }
}
