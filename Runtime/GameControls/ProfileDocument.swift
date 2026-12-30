import Foundation
import Observation

/// The edits in one controls window. Keep the original draft until a save
/// succeeds or the user chooses to revert or discard it.
@MainActor
@Observable
package final class ProfileDocument {
  package let files: ProfileFiles
  package let recoveredDrafts: [ProfileFiles.RecoveredDraft]
  package var history: ProfileHistory
  package var message: String?
  private var savedFile: ProfileStore.FileState
  private var restored: ProfileStore.OpenedProfile?
  private var savedWithDraft = false
  private var requestedSave: ControlProfile?
  package private(set) var pending: Task<Bool, Never>?

  package init(files: ProfileFiles, contents: ProfileFiles.Contents) {
    self.files = files
    recoveredDrafts = contents.recoveredDrafts
    var history = ProfileHistory(contents.saved?.profile ?? ControlProfile(name: files.title))
    if let draft = contents.draft { history.change(to: draft.profile) }
    self.history = history
    restored = contents.draft
    savedFile = contents.savedFile
    message = contents.problem
    if contents.draft != nil {
      let recovery = "Your unsaved changes from last time are back. Save or revert them."
      message = [message, recovery].compactMap { $0 }.joined(separator: " ")
    }
  }

  package var hasUnsavedChanges: Bool {
    history.hasUnsavedChanges || (restored != nil && !savedWithDraft)
  }
  package var canSave: Bool {
    if case .saved = savedFile { return history.hasUnsavedChanges || restored != nil }
    return true
  }

  package func save(onSaved: @escaping @MainActor (ControlProfile) -> Void) {
    // Another window may have saved since the first attempt. When only
    // cleanup failed, retry it without writing or applying the layout again.
    if savedWithDraft && !history.hasUnsavedChanges {
      perform { [self] in try await removeDraft() }
      return
    }
    let profile = history.current
    let saved = savedFile
    perform { [self] in
      requestedSave = profile
      try await files.save(profile, ifUnchangedFrom: saved)
      requestedSave = nil
      history.markSaved(profile)
      savedFile = .saved(profile)
      savedWithDraft = restored != nil
      onSaved(profile)
      try await removeDraft()
    }
  }

  package func revert() {
    perform { [self] in
      try await removeDraft()
      requestedSave = nil
      history.revert()
    }
  }

  private func removeDraft() async throws {
    guard let restored else { return }
    // Keep the handle for a retry. Cleanup alone must not block closing after a save.
    do {
      try await files.discard(restored)
    } catch {
      guard savedWithDraft else { throw error }
      throw DraftCleanupError()
    }
    self.restored = nil
    savedWithDraft = false
  }

  private struct DraftCleanupError: LocalizedError {
    var errorDescription: String? {
      "Your layout was saved, but the old draft could appear again. Click Save to retry removing it."
    }
  }

  package func importProfile(from url: URL) {
    load { try await ProfileFiles.read(from: url) }
  }

  package func recover(_ draft: ProfileFiles.RecoveredDraft) {
    load { [files] in try await files.readDraft(draft) }
  }

  private func load(_ read: @escaping @MainActor () async throws -> ControlProfile) {
    perform { [self] in
      let imported = try await read()
      history.change(to: imported)
      message = "Imported. Save to keep it."
    }
  }

  package func exportProfile(to url: URL) {
    let profile = history.current
    perform { [files] in try await files.export(profile, to: url) }
  }

  /// Android stopped. Finish a pending user decision before deciding what is
  /// still unsaved. The editor can already be closed while this runs.
  package func keepUnsavedChanges() async throws {
    _ = await pending?.value
    // A rejected Save can refer to the draft another window removed or
    // the previous saved layout the user chose with Undo.
    let failed = requestedSave == history.current
    guard history.hasUnsavedChanges || failed else { return }
    try await files.keepDraft(history.current, replacing: restored, afterFailedSave: failed)
  }

  private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
    guard pending == nil else { return }
    message = nil
    pending = Task {
      defer { pending = nil }
      do {
        try await operation()
        return true
      } catch {
        message = error.localizedDescription
        return false
      }
    }
  }
}
