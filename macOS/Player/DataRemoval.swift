import AppKit
import PlayerCore
import UserNotifications

extension LibraryDelegate {
  static func removalSheet(
    running: Bool, bytes: (PlayerData.Group) -> Int64
  ) -> (NSAlert, NSButton) {
    let alert = NSAlert()
    alert.messageText = running ? "Stop Android before removing data" : "Remove Emulatte data?"
    alert.informativeText = running
      ? "Stop Android, then choose Remove All Emulatte Data again. No data will be removed now."
      : """
        Emulatte moves the selected Android instances and app launchers to the Trash.         Clear the checkbox to keep all instances, their logs and downloaded Android images.

        Emulatte deletes the other records and caches, turns off Open at Login and clears notifications.         Your shared files, exports, screenshots and recordings stay in place.
        """
    func label(_ group: PlayerData.Group) -> String {
      let size = ByteCountFormatter.string(fromByteCount: bytes(group), countStyle: .file)
      return "\(group.rawValue) (\(size))"
    }
    let android = NSButton(checkboxWithTitle: label(.android), target: nil, action: nil)
    android.state = .on
    android.isEnabled = !running
    let rows = NSStackView(views: [android] + PlayerData.Group.allCases.dropFirst().map {
      NSTextField(labelWithString: label($0))
    })
    rows.orientation = .vertical
    rows.alignment = .leading
    rows.setFrameSize(rows.fittingSize)
    alert.accessoryView = rows
    if running {
      alert.addActions(primary: "Stop Android")
      alert.buttons.first?.keyEquivalent = ""
    } else {
      alert.addActions(destructive: "Remove Data")
    }
    let cancel = alert.buttons.last
    alert.window.defaultButtonCell = cancel?.cell as? NSButtonCell
    alert.window.initialFirstResponder = cancel
    cancel?.keyEquivalent = "\u{1b}"
    return (alert, android)
  }

  @objc func removeAllData() {
    guard !removingData else { return }
    showLibrary()
    guard let window = model.libraryWindow, window.attachedSheet == nil else { return }
    removingData = true
    Task {
      defer { removingData = false }
      do {
        let plan = try await Task.detached(priority: .userInitiated) {
          try PlayerData.current.removalPreview()
        }.value
        guard window.isVisible, window.attachedSheet == nil else { return }
        let session = model.session
        let running = session.phase != .stopped
        let (alert, android) = Self.removalSheet(running: running, bytes: plan.bytes)
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
        if running {
          if session.phase != .stopped { session.requestStop() }
          return
        }
        guard session.phase == .stopped else {
          if session.phase != .stopping { session.requestStop() }
          return
        }
        guard model.launcherLock != nil, !model.repairingLaunchers, model.syncTask == nil,
          !model.changingLogin, model.opening.isEmpty,
          !model.sharedFolder.active, !model.transfers.busy, GetApps.shared.downloadID == nil,
          session.beginDataRemoval()
        else {
          throw PlayerError("Emulatte is busy. Wait for other tasks to finish and try again.")
        }
        await finishRemoval(plan, android: android.state == .on, in: window)
      } catch {
        _ = await NSAlert(error: error).beginSheetModal(for: window)
      }
    }
  }

  private func finishRemoval(_ plan: PlayerData.Removal, android: Bool, in window: NSWindow) async {
    let session = model.session
    let settings = session.settings
    let progress = NSAlert()
    progress.messageText = "Removing Emulatte data…"
    progress.addButton(withTitle: "Please Wait").isEnabled = false
    progress.beginSheetModal(for: window) { _ in }
    var left: [String]
    do {
      left = try await Task.detached(priority: .userInitiated) {
        try plan.remove(android: android, settings: settings)
      }.value
    } catch {
      window.endSheet(progress.window)
      session.endDataRemoval(quitting: false)
      _ = await NSAlert(error: error).beginSheetModal(for: window)
      return
    }
    do {
      try await BackgroundLogin.remove()
    } catch {
      left.append("System Settings > General > Login Items & Extensions > Emulatte\n" + error.localizedDescription)
    }
    if Bundle.main.bundleIdentifier == PlayerPaths.identifier && Bundle.main.bundleURL.pathExtension == "app" {
      let center = UNUserNotificationCenter.current()
      center.removeAllPendingNotificationRequests()
      center.removeAllDeliveredNotifications()
    }
    window.endSheet(progress.window)
    let done = NSAlert()
    done.messageText = left.isEmpty ? "Emulatte removed the selected data" : "Some items remain"
    done.informativeText = "You can now move Emulatte itself to the Trash."
    if !left.isEmpty {
      let scroll = NSTextView.scrollableTextView()
      scroll.frame.size = NSSize(width: 420, height: 180)
      if let text = scroll.documentView as? NSTextView {
        text.isEditable = false
        text.string = left.joined(separator: "\n\n")
      }
      done.accessoryView = scroll
    }
    done.addButton(withTitle: "Quit Emulatte")
    _ = await done.beginSheetModal(for: window)
    let remaining = plan.finishRemoval()
    if !remaining.isEmpty {
      let warning = NSAlert()
      warning.messageText = "Some lock files remain"
      warning.informativeText = remaining.joined(separator: "\n\n")
      _ = await warning.beginSheetModal(for: window)
    }
    session.endDataRemoval(quitting: true)
    NSApp.terminate(nil)
  }
}
