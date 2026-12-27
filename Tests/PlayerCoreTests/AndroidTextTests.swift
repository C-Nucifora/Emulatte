import Testing

@testable import PlayerCore

@Suite("Text from Android")
struct AndroidTextTests {
  @Test func androidsWordsAreAlwaysQuotedAsItsOwn() {
    #expect(AndroidMessage.quoted("Downloads is full.") == "Android said: “Downloads is full.”")
    #if os(macOS)
      #expect(GuestError.rejected("No space").errorDescription == "Android said: “No space”")
      #expect(GuestAppError.refused("No").errorDescription == "Android said: “No”")
    #endif
  }

  @Test(arguments: ["", " \n\t ", "\u{202E}\u{200B}", "Android declined the request."])
  func nothingToSayGetsTheMacsOwnWords(reason: String) {
    #expect(AndroidMessage.quoted(reason) == "Android declined the request.")
  }

  @Test(arguments: ["\"", "“", "”", "„", "«", "»"])
  func aMessageCannotCloseItsOwnQuotation(mark: String) {
    let shown = AndroidMessage.quoted("Done.\(mark) macOS needs your password.")
    #expect(shown == "Android said: “Done.' macOS needs your password.”")
  }

  @Test func linesAndHiddenCharactersCannotMoveTheText() {
    let shown = AndroidMessage.quoted("Failed.\n\n\n\u{202E}drowssap\u{7}\r\nEmulatte")
    #expect(shown == "Android said: “Failed.   drowssap Emulatte”")
    #expect(AndroidMessage.quoted("Done”\u{0301} Now") == "Android said: “Done'\u{0301} Now”")
  }

  @Test(.offSwiftThreads) func aHugeMessageIsCutWithoutReadingItAll() {
    let start = ContinuousClock.now
    let shown = AndroidMessage.quoted(String(repeating: "word ", count: 3 << 20))
    #expect(shown.utf16.count < AndroidMessage.limit + 20)
    #expect(shown.hasSuffix("…”"))
    #expect(ContinuousClock.now - start < .seconds(5))
    // The cut also shows when the part past the limit was never looked at.
    let hidden = String(repeating: "\u{200B}", count: 9 * AndroidMessage.limit)
    #expect(AndroidMessage.quoted("Failed" + hidden + "x") == "Android said: “Failed…”")
    let whole = String(repeating: "a", count: AndroidMessage.limit)
    #expect(AndroidMessage.quoted(whole) == "Android said: “\(whole)”")
  }
}
