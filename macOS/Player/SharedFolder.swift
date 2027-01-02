import AppKit
import PlayerCore
import SwiftUI

/// Every session and reconnect needs a new folder choice. Only the temporary
/// recovery locations remain available after disconnect, until hidden or quit.
@MainActor
final class SharedFolder: ObservableObject {
  struct TemporarySave: Identifiable, Equatable {
    let sharedPath: String
    let location: FolderRecoveryLocation
    var id: UUID { location.id }
  }

  enum State: Equatable {
    case off, choosing
    case connecting(URL)
    case sharing(URL, available: Bool)
    case stopping(URL)
  }

  @Published private(set) var state = State.off
  @Published private(set) var status: String?
  @Published private(set) var saves: [TemporarySave] = []
  @Published private(set) var unavailable: Set<UUID> = []
  var onSaveWarning: ((GuestClient.SaveWarning) -> Void)?

  private let tasks: QuitTasks
  private var task: Task<Void, Never>?
  private var panel: NSOpenPanel?
  private var run = UUID()

  init(tasks: QuitTasks) {
    self.tasks = tasks
  }

  func remember(_ location: FolderRecoveryLocation, for file: URL) {
    // A previous session's worker can finish after the next one has started.
    let index = saves.firstIndex { $0.location.date <= location.date } ?? saves.endIndex
    saves.insert(TemporarySave(sharedPath: file.path, location: location), at: index)
  }

  func hide(_ location: FolderRecoveryLocation) {
    saves.removeAll { $0.id == location.id }
    unavailable.remove(location.id)
  }

  @discardableResult
  func reveal(
    _ location: FolderRecoveryLocation,
    show: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
  ) async -> Bool {
    let current = await Task.detached { location.isCurrent }.value
    guard saves.contains(where: { $0.location == location }) else { return false }
    guard current else {
      unavailable.insert(location.id)
      return false
    }
    unavailable.remove(location.id)
    show(location.url)
    return true
  }

  /// During a session, stopping still counts as active while Android's last
  /// file operation finishes.
  var active: Bool { state != .off }

  func choose(session: RuntimeManager) {
    guard let record = session.record, session.ready, session.ownsEngine else {
      if !active { status = "Start or resume Android before sharing a folder." }
      return
    }
    guard let run = begin() else { return }
    task = tasks.start { [self] in
      let message = await share(record, session: session, run: run)
      if finish(run, status: message) { session.pauseIfIdle() }
    }
  }

  func begin() -> UUID? {
    guard !active else { return nil }
    status = nil
    state = .choosing
    return run
  }

  /// A cancelled task can finish after another Android session has started.
  @discardableResult
  func finish(_ run: UUID, status: String?) -> Bool {
    guard run == self.run else { return false }
    self.run = UUID()
    self.status = status
    task = nil
    panel = nil
    state = .off
    return true
  }

  func stop() {
    task?.cancel()
    panel?.cancel(nil)
    switch state {
    case .connecting(let folder), .sharing(let folder, _): state = .stopping(folder)
    case .off, .choosing, .stopping: break
    }
  }

  /// Call when the Android session ends.
  func disconnect() {
    guard active else {
      status = nil
      return
    }
    stop()
    finish(run, status: nil)
  }

  /// Returns the message to leave behind once the folder is closed.
  private func share(_ record: SessionRecord, session: RuntimeManager, run: UUID) async -> String? {
    guard let folder = await pick(), run == self.run else { return nil }
    guard session.record?.id == record.id, session.ready, session.ownsEngine else {
      return "Nothing was shared. Android stopped or paused while you were choosing."
    }
    let scoped = folder.startAccessingSecurityScopedResource()
    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

    let name = folder.lastPathComponent
    let values = try? folder.resourceValues(forKeys: [
      .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey,
    ])
    guard folder.isFileURL, values?.isDirectory == true, values?.isPackage != true,
      values?.isSymbolicLink != true
    else {
      return "Nothing was shared. “\(name)” is not a readable, ordinary folder."
    }

    PlayerData.current.protect(folder)
    state = .connecting(folder)
    do {
      try await record.guest.shareFolder(
        folder, onSaveWarning: { [weak self] warning in self?.onSaveWarning?(warning) },
        onAvailabilityChange: { [weak self] in self?.availabilityChanged($0, run: run) },
        connected: { [weak self] in self?.connected(run) })
    } catch let save as GuestClient.UnconfirmedSave {
      // A newer share can already be active. Its status belongs to that share,
      // but the person still needs the path from this one.
      onSaveWarning?(save.warning)
      return "“\(name)” is no longer shared. Android didn’t confirm a file save."
    } catch {
      if !Task.isCancelled, !(error is CancellationError) {
        if case .connecting = state {
          return "Could not share “\(name)”. \(session.connectionFailure(error))"
        }
        return "“\(name)” is no longer shared. \(session.connectionFailure(error))"
      }
    }
    if Task.isCancelled { return "“\(name)” is no longer shared." }
    return "Android closed the connection. “\(name)” is no longer shared."
  }

  /// A late callback must not revive a folder that is stopping.
  private func connected(_ run: UUID) {
    guard run == self.run, case .connecting(let folder) = state else { return }
    state = .sharing(folder, available: true)
  }

  private func availabilityChanged(_ available: Bool, run: UUID) {
    guard run == self.run, case .sharing(let folder, let previous) = state, available != previous
    else { return }
    state = .sharing(folder, available: available)
  }

  /// `stop()` dismisses the panel, which also completes this wait.
  private func pick() async -> URL? {
    guard !Task.isCancelled else { return nil }
    let panel = NSOpenPanel()
    panel.title = "Share a Folder with Android"
    panel.message =
      "Android can read, change and add files in this folder and its subfolders until you stop sharing. Changes affect the originals on your Mac and cannot be undone here."
    panel.prompt = "Share Folder"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.allowsMultipleSelection = false
    self.panel = panel
    defer { if self.panel === panel { self.panel = nil } }
    let response = await withCheckedContinuation { continuation in
      panel.begin { continuation.resume(returning: $0) }
      NSApp.activate()
    }
    guard response == .OK, !Task.isCancelled else { return nil }
    return panel.url
  }
}

struct SharedFolderSection: View {
  @ObservedObject var folder: SharedFolder
  @ObservedObject var session: RuntimeManager

  var body: some View {
    Section {
      switch folder.state {
      case .off:
        LabeledContent("Mac folder") {
          Button("Choose Folder…") { folder.choose(session: session) }
            .disabled(!session.ready || !session.ownsEngine)
        }
        if let status = folder.status {
          Text(status).foregroundStyle(.secondary).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
      case .choosing:
        HStack {
          ProgressView().controlSize(.small)
          Text("Choosing a folder…")
          Spacer()
          Button("Cancel", action: folder.stop)
        }
      case .connecting(let url):
        row("Connecting to Android…", url: url, busy: true) {
          Button("Cancel", action: folder.stop)
        }
      case .sharing(let url, let available):
        let shared = session.phase == .paused ? "Shared, Android is paused" : "Shared with Android"
        row(available ? shared : "Folder unavailable", url: url) {
          Button("Stop Sharing", action: folder.stop)
        }
      case .stopping(let url):
        row("Stopping…", url: url, busy: true) { EmptyView() }
      }
    } header: {
      Text("Shared folder")
    } footer: {
      if let availability { Text(availability) }
      Text(
        """
        Android can read, change and add files in this folder and its subfolders. \
        Let Android finish saving before you stop sharing. Edits in place can be left incomplete. \
        If the drive can’t replace a file in one step, save under a new name. \
        If Android doesn’t confirm a replacement, sharing stops. \
        If Emulatte kept the previous version, its temporary location appears below.
        """
      )
      Text(
        "Android cannot delete or rename anything. Hidden files, links, executables and packages are not shared. Choose a folder again each time you start Android."
      )
    }

    if !folder.saves.isEmpty {
      Section {
        ForEach(folder.saves) { save in
          let location = save.location
          VStack(alignment: .leading, spacing: 6) {
            Text(location.date.formatted(date: .abbreviated, time: .standard))
              .foregroundStyle(.secondary)
            Text("Shared file")
              .font(.headline)
            Text(save.sharedPath)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
            Text("Temporary location")
              .font(.headline)
            Text(location.url.path)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
            HStack {
              Button("Show in Finder") { Task { await folder.reveal(location) } }
                .accessibilityLabel("Show temporary location for \(save.sharedPath) in Finder")
                .accessibilityValue(location.url.path)
              Button("Hide") { folder.hide(location) }
                .accessibilityLabel("Hide temporary location for \(save.sharedPath)")
                .accessibilityValue(location.url.path)
                .help("Remove this location from the list without deleting anything.")
            }
            .buttonStyle(.bordered)
            if folder.unavailable.contains(location.id) {
              Text(
                "Emulatte couldn’t verify this location. The item may have moved or been removed."
              )
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            }
          }
        }
      } header: {
        Text("Temporary save locations")
      } footer: {
        Text(
          "Move any files you want to keep before macOS clears temporary storage. Hiding a location or quitting Emulatte clears it from this list and leaves the files alone."
        )
      }
    }
  }

  private var availability: String? {
    if session.settings.mode == .attach { return "Available with the local engine only." }
    switch folder.state {
    case .off:
      return session.ready
        ? "Choose one folder to use from Android’s file picker."
        : "Start or resume Android to share a folder."
    case .sharing(_, available: false):
      return "Put the original folder back at the path above, or click Stop Sharing and choose a folder again."
    case .sharing(_, available: true):
      return session.ready ? "Open the folder from the file picker in an Android app." : nil
    case .choosing, .connecting, .stopping:
      return nil
    }
  }

  private func row(
    _ title: String, url: URL, busy: Bool = false, @ViewBuilder action: () -> some View
  ) -> some View {
    HStack {
      if busy { ProgressView().controlSize(.small) }
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        Text(url.path)
          .font(.callout)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer()
      action()
    }
  }
}
