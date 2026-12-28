import AppKit
import Lifecycle
import PlayerCore
import UserNotifications

extension LibraryDelegate {
  static func removalSheet(
    running: Bool, changed: Bool = false, changedFile: URL? = nil, blocked: String? = nil,
    updates: [URL] = [], bytes: (PlayerData.Group) -> Int64
  ) -> (NSAlert, NSButton) {
    let sharing = "Instances you keep retain your choice about sharing Android text and controls."
    let alert = NSAlert()
    alert.messageText = running ? "Stop Android before removing data" : "Remove Emulatte data?"
    alert.informativeText = running
      ? "Stop Android, then choose Remove All Emulatte Data again. No data will be removed now."
      : """
        Emulatte moves app launchers, game control layouts and drafts to the Trash. It permanently deletes settings, records and caches, turns off Open at Login and clears notifications.

        With Android instances selected, Emulatte clears their Mac permissions and moves them to the Trash. It permanently deletes downloaded Android images. You can’t recover those images from the Trash.

        If you keep instances, their logs, images and camera and network choices stay. \(sharing) Select an instance again in Android Runtime. Choose any custom engine, images or key again.
        """
    if !running, let blocked {
      alert.messageText = "Keep Android instances and remove the other data?"
      alert.informativeText = """
        Nothing has been removed. \(blocked)

        All instances, logs, downloaded Android images and camera and network choices will stay. \(sharing) Select an instance again in Android Runtime. Choose any custom engine, images or key again.

        Remove Data moves app launchers, game control layouts and drafts to the Trash. It permanently deletes settings, records and caches, turns off Open at Login and clears notifications.
        """
    } else if !running && !updates.isEmpty {
      alert.messageText = "Move both Android versions to the Trash?"
      let folders = updates.map(\.path).sorted().joined(separator: "\n")
      alert.informativeText = """
        Each folder below contains a waiting update and the previous Android version. Both will move to the Trash. Clear Android instances to keep them all.

        \(folders)

        \(alert.informativeText)
        """
    } else if !running && changed {
      alert.messageText = "The list changed. Review it again."
      if let changedFile { alert.informativeText = "Changed item\n\(changedFile.path)\n\n" + alert.informativeText }
    }
    func label(_ group: PlayerData.Group) -> String {
      let size = InstanceStorage.formatted(bytes(group))
      return "\(group.rawValue) (up to \(size))"
    }
    let android = NSButton(checkboxWithTitle: label(.android), target: nil, action: nil)
    android.state = blocked == nil ? .on : .off
    android.isEnabled = !running && blocked == nil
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
    cancel?.keyEquivalent = "\r"
    alert.window.defaultButtonCell = cancel?.cell as? NSButtonCell
    alert.window.initialFirstResponder = cancel
    return (alert, android)
  }

  /// The library window has another sheet, so nobody could see or cancel this.
  private struct LibraryBusy: Error {}

  static func busyAlert() -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "Remove All Emulatte Data didn’t start"
    alert.informativeText =
      "The library window was busy with something else, so nothing was removed. To try again, choose Remove All Emulatte Data… from the Emulatte menu."
    return alert
  }

  @objc func removeAllData() {
    guard !removingData else { return }
    showLibrary()
    guard let window = model.libraryWindow, window.attachedSheet == nil else { return }
    removingData = true
    removalNotice.drop()
    let control = DelayedProgress.Control()
    removalControl = control
    let closings = libraryClosings
    Task {
      defer {
        removingData = false
        removalControl = nil
        // Whatever stopped for this is wanted again, unless the app quits now.
        if !model.session.removingAllData { model.launcherUpkeep.resume() }
      }
      do {
        // Removing everything must not depend on a tidy-up.
        let stopping = pausingLauncherWork()
        guard try await progress(
          "Waiting for Emulatte to stop tidying up app launchers…",
          "You can choose what to remove as soon as it has stopped. If this takes long, check whether your disk responds.",
          in: window, until: control, { await stopping.value }) != nil
        else { return }
        var changed = false
        var changedFile: URL?
        var keep = false
        var blocked: String?
        var updates: [URL: InstanceState] = [:]
        while true {
          guard let plan = try await progress(
            "Checking what Emulatte has stored…",
            "Nothing has been removed yet. If this takes long, check whether your disk responds.",
            in: window, until: control, {
              try await Task.detached(priority: .userInitiated) {
                try PlayerData.current.removalPreview()
              }.value
            })
          else { return }
          guard control.reason == nil, window.isVisible else { return }
          guard window.attachedSheet == nil else { throw LibraryBusy() }
          let session = model.session
          let running = session.phase != .stopped
          let (alert, android) = Self.removalSheet(
            running: running, changed: changed, changedFile: changedFile, blocked: blocked,
            updates: Array(updates.keys),
            bytes: plan.bytes)
          if keep { android.state = .off }
          guard await alert.beginRemovalSheet(for: window) == .alertFirstButtonReturn else { return }
          if running {
            if session.phase != .stopped { session.requestStop() }
            return
          }
          guard session.phase == .stopped else {
            if session.phase != .stopping { session.requestStop() }
            return
          }
          guard !session.updates.inUse else { throw PlayerError(InstanceText.inUse) }
          guard model.launcherLock != nil, !model.hasLauncherWork,
            model.syncTask == nil,
            !model.changingLogin, model.opening.isEmpty,
            !model.sharedFolder.active, !model.transfers.busy, GetApps.shared.downloadID == nil,
            session.beginDataRemoval()
          else {
            throw PlayerError("Emulatte is busy. Wait for other tasks to finish and try again.")
          }
          do {
            try await finishRemoval(plan, android: android.state == .on, confirmed: updates, in: window)
            return
          } catch PlayerData.Removal.Review.changed(let file) {
            changed = true
            changedFile = file
            keep = android.state == .off
            blocked = nil
            updates = [:]
          } catch PlayerData.Removal.Review.waitingUpdates(let pending) {
            updates = pending
          } catch PlayerData.Removal.Review.keepInstances(let reason) {
            blocked = reason
            updates = [:]
          }
        }
      } catch is LibraryBusy {
        // The other sheet can close by itself and doesn't mention this.
        removalNotice.post(
          isBusy: { window.attachedSheet != nil },
          // It can have closed since this began, and be open again.
          isGone: { self.libraryClosings != closings },
          show: { Self.busyAlert().beginSheetModal(for: window) { _ in } })
      } catch {
        _ = await NSAlert(error: error).beginSheetModal(for: window)
      }
    }
  }

  /// The pause itself takes effect at once, before anything waits for it.
  private func pausingLauncherWork() -> Task<Void, Never> {
    model.launcherUpkeep.pause()
    return Task {
      await model.launcherCleanup.stop()
      await model.launcherUpkeep.waitUntilStopped()
    }
  }

  /// Shows a sheet if the work takes noticeably long. Nil if the person cancelled or
  /// closed the window. Throws `LibraryBusy` if another sheet is there when this one
  /// is due. The work may still go on then, but nobody waits for it.
  private func progress<Value: Sendable>(
    _ title: String, _ detail: String, in window: NSWindow, until control: DelayedProgress.Control,
    _ work: @escaping @Sendable () async throws -> Value
  ) async throws -> Value? {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
    let value = try await DelayedProgress.run(
      until: control, work,
      canShow: { window.attachedSheet == nil },
      show: {
        // Begins at once. In a task of its own, another sheet could come first.
        alert.beginSheetModal(for: window) { response in
          if response == .alertFirstButtonReturn { control.end(.cancelled) }
        }
        // No other sheet is there, so AppKit has nothing to queue this one behind.
        // Closing the window ends the wait in any case.
        while control.reason == nil, window.isVisible, alert.window.sheetParent == nil {
          try? await Task.sleep(for: .milliseconds(10))
        }
      },
      hide: {
        alert.endSheet()
        await waitUntilGone(alert, from: window)
      })
    if control.reason == .blocked { throw LibraryBusy() }
    return value
  }

  /// The next step must not take a sheet of this removal for another one. AppKit lets
  /// go of a sheet when it has slid away. Closing the window ends the wait too, but
  /// nobody has shown that a person can close it under a sheet that is stuck. The one
  /// that says "Please Wait" after a failed removal has no button that works.
  private func waitUntilGone(_ alert: NSAlert, from window: NSWindow) async {
    while removalControl?.reason == nil, window.isVisible, window.attachedSheet === alert.window {
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  private func finishRemoval(
    _ plan: PlayerData.Removal, android: Bool, confirmed: [URL: InstanceState], in window: NSWindow
  ) async throws {
    let session = model.session
    let settings = session.settings
    RecoveredSettings.beginRemoval(in: PlayerPaths.support)
    defer { RecoveredSettings.endRemoval(in: PlayerPaths.support) }
    // Moving the window while the worker clears preferences must not
    // write the library frame back. A failed attempt leaves it usable.
    let autosave = window.frameAutosaveName
    let restorable = window.isRestorable
    window.setFrameAutosaveName("")
    window.isRestorable = false
    let progress = NSAlert()
    progress.messageText = "Removing Emulatte data…"
    progress.addButton(withTitle: "Please Wait").isEnabled = false
    progress.beginSheetModal(for: window) { _ in }
    var left: [String]
    do {
      let result = try await Task.detached(executorPreference: OwnThreadExecutor.shared, priority: .userInitiated) {
        try plan.remove(android: android, settings: settings, confirmed: confirmed)
      }.value
      left = result.remaining
      removalLock = result.lock
    } catch {
      window.setFrameAutosaveName(autosave)
      window.isRestorable = restorable
      window.endSheet(progress.window)
      session.endDataRemoval(quitting: false)
      await waitUntilGone(progress, from: window)
      throw error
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
    if plan.hasRemainingInstances {
      done.informativeText += "\n\nThe remaining instances kept your choice about sharing Android text and controls."
    }
    if !left.isEmpty {
      let scroll = NSTextView.scrollableTextView()
      scroll.frame.size = NSSize(width: 420, height: 180)
      if let text = scroll.documentView as? NSTextView {
        text.isEditable = false
        text.string = left.joined(separator: "\n\n")
      }
      done.accessoryView = scroll
    }
    let recovered = RecoveredSettings.folder(in: PlayerPaths.support)
    done.addButton(withTitle: "Quit Emulatte")
    if left.contains(where: { $0.contains(recovered.path) }) {
      done.addButton(withTitle: "Show in Finder")
    }
    while await done.beginSheetModal(for: window) == .alertSecondButtonReturn {
      NSWorkspace.shared.activateFileViewerSelecting([recovered])
    }
    guard let removalLock else { return }
    var remaining: [String] = []
    do { try model.launcherLock?.removeFile() } catch { remaining.append(error.localizedDescription) }
    remaining += plan.finishRemoval(manager: removalLock)
    if !remaining.isEmpty {
      let warning = NSAlert()
      warning.messageText = "Some Emulatte files remain"
      warning.informativeText = remaining.joined(separator: "\n\n")
      if remaining.contains(where: { $0.contains(recovered.path) }) {
        warning.addActions(primary: "Show in Finder", cancel: "Close")
      }
      if await warning.beginSheetModal(for: window) == .alertFirstButtonReturn,
        warning.buttons.count > 1 {
        NSWorkspace.shared.activateFileViewerSelecting([recovered])
      }
    }
    session.endDataRemoval(quitting: true)
    NSApp.terminate(nil)
  }
}
