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

      Emulatte removes your account name, this Mac's name, network addresses and log lines with file paths or likely secrets. Logs may still contain personal information. Review the zip before sharing it. Nothing is uploaded.
      """
    let apps = NSButton(
      checkboxWithTitle: "Include Android package names, and log lines that name apps, websites or files",
      target: nil, action: nil)
    let crashes = NSButton(
      checkboxWithTitle: "Include recent crash reports", target: nil, action: nil)
    let options = NSStackView(views: [apps, crashes])
    options.orientation = .vertical
    options.alignment = .leading
    options.setFrameSize(options.fittingSize)
    sheet.accessoryView = options
    sheet.addButton(withTitle: "Save…")
    sheet.addButton(withTitle: "Cancel")
    sheet.beginSheetModal(for: window) { [weak self] response in
      guard let self, response == .alertFirstButtonReturn else { return }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = "Emulatte Diagnostics.zip"
      panel.allowedContentTypes = [.zip]
      panel.beginSheetModal(for: window) { result in
        guard result == .OK, let url = panel.url else { return }
        let bundle = Diagnostics.snapshot(
          session: self.model.session, includeApps: apps.state == .on,
          includeCrashes: crashes.state == .on)
        Task {
          do {
            try await bundle.save(to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
          } catch {
            _ = await NSAlert(error: error).beginSheetModal(for: window)
          }
        }
      }
    }
  }
}
