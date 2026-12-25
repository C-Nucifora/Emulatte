import AppKit
import PlayerCore
import UniformTypeIdentifiers

extension LibraryDelegate {
  @objc func collectDiagnostics() {
    showLibrary()
    guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
    let sheet = NSAlert()
    sheet.messageText = "Collect diagnostics"
    sheet.informativeText = """
      Save a zip with Mac and display details, runtime settings, engine and session state, image hashes, and up to \(DiagnosticsBundle.logBytes / 1024) KiB per log.

      Emulatte filters Mac names, addresses, paths and likely secrets. The Android log covers up to five minutes. Android may ask for permission. Review the filtered log before saving. Nothing is uploaded.
      """
    let apps = NSButton(
      checkboxWithTitle: "Include Android package names, and log lines that name apps, websites or files",
      target: nil, action: nil)
    let crashes = NSButton(
      checkboxWithTitle: "Include recent crash reports", target: nil, action: nil)
    let android = NSButton(
      checkboxWithTitle: "Include Android logs with app names, account names and anything apps print",
      target: nil, action: nil)
    android.state = .off
    let options = NSStackView(views: [apps, crashes, android])
    options.orientation = .vertical
    options.alignment = .leading
    options.setFrameSize(options.fittingSize)
    sheet.accessoryView = options
    sheet.addButton(withTitle: "Continue")
    sheet.addButton(withTitle: "Cancel")
    Task {
      guard await sheet.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
      var bundle = Diagnostics.snapshot(
        session: model.session, includeApps: apps.state == .on, includeCrashes: crashes.state == .on)
      if android.state == .on {
        let progress = NSAlert()
        progress.messageText = "Collecting the last five minutes of Android logs"
        progress.informativeText = "Check Android System for a permission request. This can take up to a minute."
        progress.addButton(withTitle: "Cancel")
        let request = Task { [bundle] in await bundle.collectingAndroidLog() }
        progress.beginSheetModal(for: window) { response in
          if response == .alertFirstButtonReturn { request.cancel() }
        }
        if bundle.runtime != nil { try? model.showSystem() }
        bundle = await request.value
        guard !request.isCancelled, window.attachedSheet === progress.window else { return }
        window.endSheet(progress.window, returnCode: .OK)
        showLibrary()
        guard await reviewAndroidLog(bundle.androidLog, in: window) else { return }
      }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "Emulatte Diagnostics.zip"
      panel.allowedContentTypes = [.zip]
      guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
      do {
        try await bundle.save(to: url)
        NSWorkspace.shared.activateFileViewerSelecting([url])
      } catch {
        _ = await NSAlert(error: error).beginSheetModal(for: window)
      }
    }
  }

  private func reviewAndroidLog(_ log: Data?, in window: NSWindow) async -> Bool {
    let sheet = NSAlert()
    if let log {
      sheet.messageText = "Review android.log (\(log.count.formatted()) bytes)"
      sheet.informativeText = """
        The filter can miss names, messages and secrets that apps print. Review the log before sharing. Cancel to leave it out and start again.
        """
      let scroll = NSTextView.scrollableTextView()
      scroll.setFrameSize(NSSize(width: 540, height: 240))
      if let text = scroll.documentView as? NSTextView {
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.string = String(decoding: log, as: UTF8.self)
        text.scrollRangeToVisible(NSRange(location: 0, length: 0))
      }
      sheet.accessoryView = scroll
      sheet.addButton(withTitle: "Save…")
    } else {
      sheet.messageText = "Android log unavailable"
      sheet.informativeText = """
        Check that Android is running and unlocked, and allow access if asked. Older images cannot share logs. You can still save the other diagnostics.
        """
      sheet.addButton(withTitle: "Save Without Log…")
    }
    sheet.addButton(withTitle: "Cancel")
    return await sheet.beginSheetModal(for: window) == .alertFirstButtonReturn
  }
}
