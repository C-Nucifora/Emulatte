import AppKit
import PlayerCore

extension LibraryModel {
  func renameInstance() {
    session.manageInstance { [self] entry, name in
      guard let proposed = Self.proposedName(for: entry, named: name),
        session.settings.selection?.id == entry.instance else { return }
      try await Task.detached(priority: .userInitiated) {
        try InstanceStore().rename(entry, to: proposed)
      }.value
      session.error = nil
      session.updates.refresh()
    }
  }

  private static func proposedName(for entry: InstanceEntry, named name: String) -> String? {
    let alert = NSAlert()
    alert.messageText = "Rename \(name)?"
    let field = NSTextField(string: entry.name)
    field.sizeToFit()
    field.setAccessibilityLabel("Android instance name")
    field.setAccessibilityIdentifier("android-instance-name")
    alert.accessoryView = field
    alert.addActions(primary: "Rename")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    return field.stringValue
  }

  func removeInstance() {
    session.manageInstance { [self] entry, name in
      claimLaunchers()
      guard launcherLock != nil else {
        throw PlayerError("Emulatte couldn’t lock the app launchers. Close any other copy of Emulatte and try again.")
      }
      let requested = session.settings
      let (tools, state, detail) = try await Task.detached(priority: .userInitiated) {
        guard let tools = try requested.instanceTools() else { throw PlayerError("The engine is not configured.") }
        let state = try tools.checkRemoval(entry)
        let detail = state.kind == .oldLayout ? InstanceStore.summary(of: entry.folder) : nil
        return (tools, state, detail)
      }.value
      guard let usage = await InstanceStorageReader.usageForRemoval(entry, state: state) else {
        throw PlayerError("Emulatte couldn’t measure the space this Android instance uses.")
      }
      guard session.settings == requested,
        Self.confirmRemoval(entry, named: name, usage: usage, detail: detail),
        session.settings == requested
      else { return }
      try await session.removeInstance(entry, tools: tools, library: self)
    }
  }

  private static func confirmRemoval(
    _ entry: InstanceEntry, named name: String, usage: InstanceStorage, detail: String?
  ) -> Bool {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "Move \(name) to the Trash?"
    let effects = "The folder and its data stay in the Trash until you empty it. Putting the folder back won’t restore settings, sharing permissions or app launchers."
    alert.informativeText = [detail, usage.summary + ".", usage.sharingNote, effects]
      .compactMap { $0 }.joined(separator: " ")
    alert.addActions(primary: "Show in Finder", destructive: "Move to Trash")
    let choice = alert.runModal()
    if choice == .alertFirstButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([entry.folder]) }
    return choice == .alertSecondButtonReturn
  }
}
