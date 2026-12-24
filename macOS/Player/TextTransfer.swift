import AppKit
import PlayerCore
import PlayerInput

/// Copies once, from an Edit menu action. The normal copy and paste shortcuts
/// stay inside Android. `ClipboardSync` handles the optional automatic sync.
@MainActor
enum TextTransfer {
  static func copy(
    to destination: InputView.ClipboardDestination, using guest: GuestClient,
    board: NSPasteboard, isCurrent: @MainActor () -> Bool
  ) async throws {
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
      guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
      guard board.changeCount == original else { throw changed }
      try await guest.setClipboardText(text)
    case .mac:
      let text = try await guest.clipboardText()
      guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
      guard board.changeCount == original else { throw changed }
      board.prepareForNewContents(with: .currentHostOnly)
      guard board.setString(text, forType: .string) else {
        throw PlayerError("The Mac clipboard could not accept the text.")
      }
    }
  }

  private static let changed = PlayerError(
    "The Mac clipboard changed during the transfer. Try again.")
}
