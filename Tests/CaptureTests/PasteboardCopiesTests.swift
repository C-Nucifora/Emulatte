import Testing

@testable import WindowCapture

@Suite("Delayed screenshot copies")
struct PasteboardCopiesTests {
  @Test func anotherAppsCopyWinsWhileAWindowIsEncoding() {
    var copies = PasteboardCopies()
    let first = copies.begin(changeCount: 41)
    let accepted = copies.finish(first, changeCount: 42)
    #expect(!accepted)
  }

  @Test(arguments: [false, true])
  func onlyTheNewestRequestCanFinishOnce(olderFinishesFirst: Bool) {
    var copies = PasteboardCopies()
    let first = copies.begin(changeCount: 1)
    let second = copies.begin(changeCount: 1)
    if olderFinishesFirst {
      let obsolete = copies.finish(first, changeCount: 1)
      #expect(!obsolete)
    }
    let accepted = copies.finish(second, changeCount: 1)
    let late = copies.finish(first, changeCount: 1)
    let repeated = copies.finish(second, changeCount: 1)
    #expect(accepted && !late && !repeated)
  }

  @Test func aClosedWindowLeavesThePasteboardAlone() {
    var copies = PasteboardCopies()
    let request = copies.begin(changeCount: 8)
    copies.cancel()
    let accepted = copies.finish(request, changeCount: 8)
    #expect(!accepted)
  }
}
