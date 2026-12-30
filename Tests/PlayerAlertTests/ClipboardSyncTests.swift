import AppKit
import Testing

@testable import Emulatte

@MainActor
struct ClipboardSyncTests {
  @Test func aLaterMacCopyHasItsOwnChangeCount() throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let count = try TextTransfer.writeToMac("same", board: board)
    #expect(board.changeCount == count)
    let guest = try #require(board.pasteboardItems?.first)
    #expect(guest.string(forType: .string) == "same")
    #expect(!TextTransfer.canSyncToAndroid(guest))

    board.clearContents()
    try #require(board.setString("same", forType: .string))
    #expect(board.changeCount != count)
    let mac = try #require(board.pasteboardItems?.first)
    #expect(TextTransfer.canSyncToAndroid(mac))
  }

  @Test func manualAndroidCopiesKeepTheirOriginAcrossLaunchers() throws {
    let guest = try TextTransfer.androidItem("same")
    #expect(guest.string(forType: .string) == "same")
    #expect(!TextTransfer.canSyncToAndroid(guest))

    let mac = NSPasteboardItem()
    try #require(mac.setString("same", forType: .string))
    #expect(TextTransfer.canSyncToAndroid(mac))
    try #require(mac.setString("1", forType: .init("org.nspasteboard.ConcealedType")))
    #expect(!TextTransfer.canSyncToAndroid(mac))
  }
}
