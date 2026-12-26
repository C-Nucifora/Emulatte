import AppKit
import PlayerCore
import UniformTypeIdentifiers

extension LibraryDelegate {
  static func diagnosticsSheet() -> (sheet: NSAlert, apps: NSButton, crashes: NSButton, android: NSButton) {
    let sheet = NSAlert()
    sheet.messageText = "Collect diagnostics"
    sheet.informativeText = """
      Save a zip with Mac and display details, runtime settings, engine and session state, and up to \(DiagnosticsBundle.logBytes / 1024) KiB per log. \(DiagnosticsBundle.releaseNotice)

      \(DiagnosticsBundle.androidLogNotice)

      Emulatte filters Mac names, addresses, paths and likely secrets. Review the zip before sharing. Nothing is uploaded.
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
    sheet.addButton(withTitle: "Collect")
    sheet.addButton(withTitle: "Cancel")
    return (sheet, apps, crashes, android)
  }

  @objc func collectDiagnostics() {
    showLibrary()
    guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
    let (sheet, apps, crashes, android) = Self.diagnosticsSheet()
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
        Scroll through the full log before saving. The filter can miss names, messages, split secrets and encoded text.
        """
      let scroll = NSTextView.scrollableTextView()
      scroll.setFrameSize(NSSize(width: 540, height: 240))
      scroll.hasVerticalScroller = true
      guard let text = scroll.documentView as? NSTextView else { return false }
      text.isEditable = false
      text.isRichText = false
      text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
      text.string = String(decoding: log, as: UTF8.self)
      text.scrollRangeToVisible(NSRange(location: 0, length: 0))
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
