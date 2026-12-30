import AppKit
import Testing

@testable import Emulatte

@MainActor
struct ClipboardSyncTests {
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
