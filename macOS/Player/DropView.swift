import AppKit
import EngineClient
import PlayerCore

/// The content view surrounds InputView. AppKit routes drags here without
/// putting an overlay between the input view and the mouse.
@MainActor
final class DropView: NSView {
  private static let unavailableKey = "contentOfferUnavailableSession"
  private let sharedDefaults = UserDefaults(suiteName: PlayerPaths.identifier)
  private var target: (session: UUID, package: String, port: Int)?
  private var offers: GuestOfferSession?
  private var canDrop: (() -> Bool)?
  private var task: Task<Void, Never>?
  private var progress: NSAlert?

  func attach(
    guest: GuestClient, link: ManagerLink?, package: String, port: Int, canDrop: @escaping () -> Bool
  ) {
    guard let record = SessionRecord.current(), record.guest.route == guest.route else {
      return
    }
    if offers == nil { offers = GuestOfferSession(guest: guest, link: link) }
    target = (record.id, package, port)
    self.canDrop = canDrop
    let promises = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    registerForDraggedTypes([.fileURL, .string] + promises)
  }

  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard let target, task == nil, canDrop?() == true,
      sharedDefaults?.string(forKey: Self.unavailableKey) != target.session.uuidString,
      sender.draggingSourceOperationMask.contains(.copy)
    else { return [] }
    return .copy
  }

  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard draggingEntered(sender) == .copy, let target, let offers, let window,
      SessionRecord.current()?.id == target.session
    else { return false }
    do {
      let content = try Self.content(from: sender.draggingPasteboard)
      task = Task { [self] in
        defer { task = nil }
        var failure: String?
        let total: Int
        switch content {
        case .text: total = 0
        case .files(let urls): total = urls.count
        }
        do {
          try await offers.send(content, package: target.package, port: target.port) {
            [weak self] index, name in
            await self?.showProgress(index, of: total, name: name)
          }
          if await offers.isSupported == false {
            sharedDefaults?.set(target.session.uuidString, forKey: Self.unavailableKey)
            unregisterDraggedTypes()
          }
        } catch GuestOfferError.unsupported {
          failure = total == 0
            ? "This app doesn't accept plain text."
            : "This app can't open these files. You'll find them in Android Downloads."
        } catch GuestError.locked {
          failure = "Unlock Android System and try again."
          if total > 0 { failure = "Unlock Android System. The files are in Android Downloads." }
        } catch {
          let copy = error as? GuestOfferSession.InterruptedCopy
          let cause = copy?.cause ?? error
          if let record = SessionRecord.current(), record.id == target.session, record.refreshRate != nil {
            EngineLog.recordWindowFailure(cause, in: record.runtime)
          }
          var reason = BootFailure.connection(cause, labels: .current)
          if let copy { reason = "\(copy.message) \(reason)" }
          failure = total > 0 ? reason + " Check Android Downloads before trying again." : reason
        }
        endProgress()
        if !Task.isCancelled, let failure { showError(failure, in: window) }
      }
      return true
    } catch {
      showError(error.localizedDescription, in: window)
      return false
    }
  }

  private static func content(from board: NSPasteboard) throws -> GuestOffer {
    guard !board.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil) else {
      throw PlayerError("Save the files on your Mac first, then drop them here.")
    }
    guard let items = board.pasteboardItems, !items.isEmpty else {
      throw PlayerError("Drop files or plain text.")
    }
    if items.contains(where: { $0.types.contains(.fileURL) }) {
      let urls = try items.map { item in
        guard let value = item.string(forType: .fileURL), let url = URL(string: value),
          url.isFileURL
        else { throw PlayerError("Drop files and text separately.") }
        return url
      }
      return .files(urls)
    }
    guard items.count == 1, let item = items.first,
      GuestClipboardChanges.allowsText(types: item.types.map(\.rawValue)),
      let text = item.string(forType: .string), !text.isEmpty
    else { throw PlayerError("Drop one plain text item. Private clips can't be sent.") }
    return .text(text)
  }

  private func showProgress(_ index: Int, of total: Int, name: String) {
    guard let window, !Task.isCancelled else { return }
    let status = "Sending file \(index) of \(total) to Android Downloads"
    if let progress {
      progress.messageText = status
      progress.informativeText = name
      return
    }
    let sheet = NSAlert()
    sheet.messageText = status
    sheet.informativeText = name
    let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 260, height: 16))
    bar.isIndeterminate = true
    bar.startAnimation(nil)
    sheet.accessoryView = bar
    sheet.addButton(withTitle: "Cancel")
    progress = sheet
    sheet.beginSheetModal(for: window) { [weak self] response in
      if response == .alertFirstButtonReturn { self?.task?.cancel() }
    }
  }

  func cancel() {
    task?.cancel()
    endProgress()
  }

  private func endProgress() {
    guard let progress else { return }
    self.progress = nil
    if let window, window.attachedSheet === progress.window {
      window.endSheet(progress.window, returnCode: .OK)
    }
  }

  private func showError(_ message: String, in window: NSWindow) {
    let sheet = NSAlert()
    sheet.messageText = "Couldn't share with \(window.title)"
    sheet.informativeText = message
    sheet.beginSheetModal(for: window)
  }
}
