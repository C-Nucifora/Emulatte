import Foundation

/// One package's saved controls and recovery draft. The folder locks can
/// wait for another launcher, so all file operations run on a dispatch queue.
package struct ProfileFiles: Sendable {
  package let package: String
  package let title: String
  private let profiles: ProfileStore
  private let drafts: ProfileStore
  private let recovery: (any DraftRecovery)?

  package typealias RecoveredDraft = (url: URL, date: Date, version: ProfileStore.FileVersion)

  package protocol DraftRecovery: Sendable {
    func save(_ data: Data, for package: String) throws
    func copies(for package: String) -> [RecoveredDraft]
    func checkExport(to url: URL) throws
  }

  package init(
    package: String, title: String, profiles: ProfileStore, drafts: ProfileStore,
    recovery: (any DraftRecovery)? = nil
  ) {
    self.package = package
    self.title = title
    self.profiles = profiles
    self.drafts = drafts
    self.recovery = recovery
  }

  package struct LegacyImportFailure: Error {}

  /// An existing profile wins, including one saved between the check and
  /// the import of an earlier launcher's key layout.
  package func load(legacyData: Data?) async throws -> ControlProfile {
    try await Self.perform {
      let current = try profiles.profile(for: package)
      let fallback = current?.profile ?? ControlProfile(name: title)
      guard current?.origin != .user, let legacyData else { return fallback }
      do {
        let earlier = try ControlProfile(name: title, legacyData: legacyData)
        guard !earlier.controls.isEmpty else { return fallback }
        try profiles.save(earlier, for: package, replacing: false)
        return earlier
      } catch ProfileStoreError.alreadyExists {
        return try profiles.profile(for: package)?.profile ?? fallback
      } catch {
        throw LegacyImportFailure()
      }
    }
  }

  package struct Contents: Sendable {
    package let saved: ResolvedProfile?
    package let savedFile: ProfileStore.FileState
    package let draft: ProfileStore.OpenedProfile?
    package let problem: String?
    package var recoveredDrafts: [RecoveredDraft] = []
  }

  /// Read the two files independently. A damaged profile must not hide a good
  /// draft, and a damaged draft must not prevent editing the saved controls.
  package func openEditor() async -> Contents {
    var saved: ResolvedProfile?
    var savedFile = ProfileStore.FileState.missing
    var draft: ProfileStore.OpenedProfile?
    var problems: [String] = []
    do {
      saved = try await Self.perform { try profiles.editorProfile(for: package) }
      if let saved, saved.origin == .user { savedFile = .saved(saved.profile) }
    } catch let damage as ProfileStore.Damage {
      savedFile = damage.state
      if damage.state.needsRecovery {
        let warning = profiles.recoverOversized == nil
          ? "Export your edits to a different folder."
          : "Saving moves the original to Recovered Settings."
        problems.append("\(damage.localizedDescription) \(warning)")
      } else if case .unsupportedVersion(let version) = damage.error, version > ControlProfile.currentVersion {
        problems.append(damage.localizedDescription)
      } else {
        problems.append("\(damage.localizedDescription) Saving replaces the damaged profile.")
      }
    } catch {
      savedFile = .unavailable
      problems.append("Could not read the saved controls. \(error.localizedDescription)")
    }
    do {
      draft = try await Self.perform { try drafts.openProfile(for: package) }
    } catch {
      problems.append(
        "Could not read the draft. \(error.localizedDescription) The file is still there.")
    }
    var contents = Contents(
      saved: saved, savedFile: savedFile, draft: draft,
      problem: problems.isEmpty ? nil : problems.joined(separator: " "))
    if let recovery {
      contents.recoveredDrafts = (try? await Self.perform { recovery.copies(for: package) }) ?? []
    }
    return contents
  }

  package func save(
    _ profile: ControlProfile, ifUnchangedFrom saved: ProfileStore.FileState? = nil
  ) async throws {
    try await Self.perform {
      try profiles.save(profile, for: package, replacing: true, ifUnchangedFrom: saved)
    }
  }

  package func discard(_ opened: ProfileStore.OpenedProfile) async throws {
    try await Self.perform { _ = try drafts.updateDraft(nil, for: package, replacing: opened) }
  }

  /// A crash after reopening must not cost the draft. Nor should a window
  /// with no further edits recreate a draft another activity already saved.
  package func keepDraft(
    _ profile: ControlProfile, replacing opened: ProfileStore.OpenedProfile?,
    afterFailedSave: Bool = false
  ) async throws {
    // After a failed Save, rewrite even the original draft. Another
    // editor may still be about to remove the file it opened.
    guard afterFailedSave || profile != opened?.profile else { return }
    try await Self.perform {
      if afterFailedSave, (try? profiles.userProfile(for: package)) == profile { return }
      do {
        if try drafts.updateDraft(profile, for: package, replacing: opened) { return }
      } catch {
        if recovery == nil { throw error }
      }
      // Another window may have kept or saved exactly these edits.
      if (try? drafts.userProfile(for: package)) == profile
        || (try? profiles.userProfile(for: package)) == profile { return }
      guard let recovery else { throw ProfileStoreError.changed }
      try recovery.save(profile.fileData(), for: package)
    }
  }

  package static func read(from url: URL) async throws -> ControlProfile {
    try await perform { try ProfileStore.read(from: url) }
  }

  package func readDraft(_ draft: RecoveredDraft) async throws -> ControlProfile {
    try await Self.perform {
      // Copies may rotate while an editor is open.
      guard let recovery, recovery.copies(for: package).contains(where: { $0 == draft }) else {
        throw CocoaError(.fileReadNoSuchFile)
      }
      return try ProfileStore.openProfile(at: draft.url, matching: draft.version).profile
    }
  }

  package func export(_ profile: ControlProfile, to url: URL) async throws {
    try await Self.perform {
      try ProfileStore.checkExport(to: url, outside: [profiles.folder, drafts.folder])
      try recovery?.checkExport(to: url)
      try ProfileStore.write(profile, to: url)
    }
  }

  private static func perform<T: Sendable>(
    _ work: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(with: Result { try work() })
      }
    }
  }
}
