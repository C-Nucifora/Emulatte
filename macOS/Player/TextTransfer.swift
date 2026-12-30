import AppKit
import PlayerCore
import PlayerInput

/// Copies once, from an Edit menu action. The normal copy and paste shortcuts
/// stay inside Android. `ClipboardSync` handles the optional automatic sync.
@MainActor
enum TextTransfer {
  // The next key window may belong to a different process, and the watch
  // may have been disconnected when the copy finished.
  private static let androidOrigin = NSPasteboard.PasteboardType("org.local.emulatte.android-text")

  static func androidItem(_ text: String) throws -> NSPasteboardItem {
    let item = NSPasteboardItem()
    guard item.setString(text, forType: .string), item.setString("1", forType: androidOrigin) else {
      throw PlayerError("The Mac clipboard could not accept the text.")
    }
    return item
  }

  static func canSyncToAndroid(_ item: NSPasteboardItem) -> Bool {
    !item.types.contains(androidOrigin)
      && GuestClipboardChanges.allowsText(types: item.types.map(\.rawValue))
  }

  // Another app can take ownership before writeObjects returns.
  static func writeToMac(_ text: String, board: NSPasteboard) throws -> Int {
    let item = try androidItem(text)
    let count = board.prepareForNewContents(with: .currentHostOnly)
    guard board.writeObjects([item]) else {
      throw PlayerError("The Mac clipboard could not accept the text.")
    }
    return count
  }

  static func copy(
    to destination: InputView.ClipboardDestination, using guest: GuestClient,
    board: NSPasteboard, isCurrent: @MainActor () -> Bool
  ) async throws -> Int? {
    guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
    let original = board.changeCount
    switch destination {
    case .android:
      guard let items = board.pasteboardItems, items.count == 1,
        let item = items.first, !item.types.contains(.fileURL),
        !item.types.contains(.init("org.nspasteboard.ConcealedType")),
        !item.types.contains(.init("org.nspasteboard.TransientType")),
        let text = item.string(forType: .string), !text.isEmpty
      else {
        throw PlayerError(
          "Copy one plain text item on the Mac. Private clips and files cannot be sent.")
      }
      func validate() throws {
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        guard board.changeCount == original else { throw changed }
      }
      try validate()
      try await guest.setClipboardText(text, validate: validate)
      return nil
    case .mac:
      let text = try await guest.clipboardText()
      guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
      guard board.changeCount == original else { throw changed }
      return try writeToMac(text, board: board)
    }
  }

  private static let changed = PlayerError(
    "The Mac clipboard changed during the transfer. Try again.")
}
