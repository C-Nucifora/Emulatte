import AppKit
import PlayerCore

extension LibraryModel {
  func renameInstance() {
    session.manageInstance { [self] entry, name in
      guard let proposed = Self.proposedName(for: entry, named: name),
        session.settings.selection?.id == entry.instance else { return }
      let requested = session.settings
      try await Task.detached(priority: .userInitiated) {
        guard let tools = try requested.instanceTools() else { throw PlayerError("The engine is not configured.") }
        try tools.rename(entry, to: proposed)
      }.value
      session.error = nil
      session.updates.refresh()
    }
  }

  private static func proposedName(for entry: InstanceEntry, named name: String) -> String? {
    let alert = NSAlert()
    alert.messageText = "Rename \(name)?"
    let field = NSTextField(string: entry.name)
    field.cell?.usesSingleLineMode = true
    field.cell?.isScrollable = true
    field.sizeToFit()
    field.setAccessibilityLabel("Android instance name")
    field.setAccessibilityIdentifier("android-instance-name")
    alert.accessoryView = field
    alert.addActions(primary: "Rename")
    // Size the field for the short label, then let the full name scroll.
    field.stringValue = entry.editableName
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    return field.stringValue
  }

  func useThisAndroid() {
    session.manageInstance { [self] entry, name in
      let requested = session.settings
      let (tools, adoption) = try await Task.detached(priority: .userInitiated) {
        guard let tools = try requested.instanceTools() else { throw PlayerError("The engine is not configured.") }
        return (tools, try tools.checkAdoption(entry))
      }.value
      guard session.settings == requested else { return }
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = "Use \(name) with these disk folders?"
      alert.informativeText = adoption.detail
      alert.addActions(primary: "Show in Finder", destructive: "Use This Android")
      let choice = alert.runModal()
      if choice == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([entry.folder]) }
      guard choice == .alertSecondButtonReturn, session.settings == requested else { return }
      try await Task.detached(priority: .userInitiated) {
        try tools.adopt(adoption)
      }.value
      guard session.settings == requested else { return }
      session.error = nil
      session.checkInstanceAgain()
    }
  }

  func removeInstance() { removeInstanceFromList(nil) }

  func removeInstanceFromList(_ row: InstanceEntry?) {
    session.manageInstance(row: row) { [self] entry, name in
      claimLaunchers()
      guard launcherLock != nil else {
        throw PlayerError("Emulatte couldn’t lock the app launchers. Close any other copy of Emulatte and try again.")
      }
      let requested = session.settings
      let (tools, state) = try await Task.detached(priority: .userInitiated) {
        // The picker may still be on New Android, without an image folder.
        // Validate the engine for this row without changing the saved selection.
        guard let id = entry.instance else { throw PlayerError(InstanceText.changedInstance) }
        var checking = requested
        checking.images = nil
        checking.selection = InstanceSelection(id: id)
        guard let tools = try? checking.instanceTools() else {
          throw PlayerError(InstanceText.cannotCheckRemoval)
        }
        return (tools, try tools.checkRemoval(entry))
      }.value
      let usage = await InstanceStorageReader.usageForRemoval(entry, state: state)
      var contents: String?
      if state.kind == .oldLayout, usage != nil {
        contents = await Task.detached(priority: .userInitiated) {
          InstanceStore.summary(of: entry.folder)
        }.value
      }
      let detail = InstanceText.removal(kind: state.kind, usage: usage, contents: contents, entry: entry)
      guard session.settings == requested,
        Self.confirmRemoval(entry, named: name, detail: detail),
        session.settings == requested
      else { return }
      try await session.removeInstance(entry, tools: tools, library: self)
    }
  }

  private static func confirmRemoval(
    _ entry: InstanceEntry, named name: String, detail: String
  ) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Move \(name) to the Trash?"
    alert.informativeText = detail
    alert.addActions(primary: "Show in Finder", destructive: "Move to Trash")
    let choice = alert.runModal()
    if choice == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([entry.folder]) }
    return choice == .alertSecondButtonReturn
  }
}
