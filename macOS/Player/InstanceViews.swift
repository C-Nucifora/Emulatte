import AppKit
import PlayerCore
import SwiftUI

struct InstancePicker: View {
  let model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @ObservedObject var updates: InstanceUpdates
  @State private var snapshot: InstanceStorageReader.Snapshot?
  @State private var expanded = false
  @State private var visible = false
  @State private var reload = UUID()
  @State private var counterRefresh = UUID()
  @State private var entries: [InstanceEntry] = []
  @State private var managing = false
  @State private var sizes: [String: String] = [:]

  private struct ListKey: Equatable {
    let selected: UUID?
    let ready: Bool
    let phase: RuntimeManager.Phase
    let state: InstanceState?
    let diskFull: Bool
    let visible: Bool
    let reload: UUID
  }

  private var selected: UUID? { session.settings.selection?.id }

  private var listKey: ListKey {
    ListKey(
      selected: selected, ready: session.canChangeInstance, phase: session.phase,
      state: updates.problem == nil && updates.snapshot?.id == selected ? updates.snapshot?.state : nil,
      diskFull: session.diskWarning != nil, visible: visible, reload: reload)
  }

  var body: some View {
    let active = entries.filter { $0.instance != nil }
    let dated = entries.filter { $0.setAside != nil }
    Section {
      Picker("Android instance", selection: Binding(
        get: { selected },
        set: { choice in
          guard let choice, let entry = entries.first(where: { $0.instance == choice }) else {
            return
          }
          session.selectInstance(entry)
        }
      )) {
        if selected == nil {
          Text("New Android").tag(nil as UUID?)
        } else if let selected, !entries.contains(where: { $0.instance == selected }) {
          Text("Unavailable · \(selected.uuidString.prefix(8))").tag(Optional(selected))
        }
        ForEach(active) { entry in
          Text(title(entry)).tag(entry.instance)
        }
      }
      .pickerStyle(.menu)
      .disabled(active.isEmpty || !session.canChangeInstance)
      .accessibilityIdentifier("android-instance")
      .help("Choose the Android instance and data disk to start")
      .background(RuntimeWindowVisibility(visible: $visible))
      if let selected, let snapshot, snapshot.selected == selected,
        let entry = entries.first(where: { $0.instance == selected })
      {
        if let usage = snapshot.usage {
          StorageRow(
            entry: entry, identifier: entry.identifier(in: entries), storage: usage,
            state: snapshot.canShowBreakdown && snapshot.state == listKey.state ? snapshot.state : nil,
            session: session, expanded: $expanded, counterRefresh: counterRefresh
          ).id(entry.id)
        } else {
          Text("Emulatte couldn’t measure the space this Android instance uses.")
        }
      } else if selected != nil && snapshot?.selected != selected {
        ProgressView("Checking disk space…").controlSize(.small)
      }
      if selected != nil {
        HStack {
          Button("Rename Instance…", action: model.renameInstance)
            .help("Change the name in the Android instance picker")
          Button("Remove Instance…", action: model.removeInstance)
            .help("Move this Android instance and its data to the Trash")
        }
        .disabled(!session.canManageInstance)
      }
      if !entries.isEmpty {
        Button(managing ? "Hide Instance List" : "Manage Instances") { managing.toggle() }
          .task(id: managing ? entries : []) {
            sizes = [:]
            guard managing else { return }
            for entry in entries {
              guard !Task.isCancelled else { return }
              let usage = await InstanceStorageReader.usageForRow(entry)
              guard !Task.isCancelled else { return }
              sizes[entry.id] = usage?.summary ?? "Emulatte couldn’t measure the space this Android instance uses."
            }
          }
        if managing {
          ForEach(active) { entry in managementRow(entry) }
        }
      }
      if session.selectingInstance {
        ProgressView("Checking Android instance…").controlSize(.small)
      } else if selected != nil {
        Button(RuntimeLabels.setUpAnother) { session.chooseImages(nil) }
          .disabled(!session.canChangeInstance)
      }
    }
    .task(id: listKey) {
      guard visible else { return }
      let key = listKey
      repeat {
        InstanceStorageReader.shared.refresh(
          selected: key.selected, state: key.state, list: { entries = $0 }
        ) { snapshot = $0 }
        guard let interval = InstanceStorageReader.refreshInterval(
          running: key.phase == .running, visible: key.visible)
        else { return }
        do { try await Task.sleep(for: interval) } catch { return }
        // Refresh the counters on the same tick, independently of disk I/O.
        counterRefresh = UUID()
      } while !Task.isCancelled
    }
    .onChange(of: expanded) { if expanded { reload = UUID() } }
    .onChange(of: selected) { expanded = false }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      reload = UUID()
    }
    .onChange(of: updates.snapshot?.record) { reload = UUID() }
    if managing && !dated.isEmpty {
      Section("Set Aside Earlier") {
        ForEach(dated) { entry in managementRow(entry) }
      }
    }
  }

  private func managementRow(_ entry: InstanceEntry) -> some View {
    let name = entry.managementName(in: entries)
    return VStack(alignment: .leading, spacing: 6) {
      Text(entry.setAside == nil ? title(entry) : name).font(.headline)
      if entry.setAside != nil, let detail = entry.detail { Text(detail) }
      if let date = entry.folderCreated {
        Text("Created \(date.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary)
      }
      if let advice = entry.recoveryAdvice { Text(advice) }
      Text(sizes[entry.id] ?? "Checking disk space…").foregroundStyle(.secondary)
      HStack {
        Button(InstanceText.showInFinder) { NSWorkspace.shared.activateFileViewerSelecting([entry.folder]) }
          .accessibilityLabel("Show \(name) in Finder")
        if entry.canRemove {
          Button("Move to Trash…") { model.removeInstanceFromList(entry) }
            .accessibilityLabel("Move \(name) to Trash…")
            .disabled(!session.canManage(entry))
        }
      }
    }
  }

  private func title(_ entry: InstanceEntry) -> String {
    let name = entry.detail.map { "\(entry.isolatedName) · \($0)" } ?? entry.isolatedName
    return "\(name) · \(entry.identifier(in: entries))"
  }
}

private struct StorageRow: View {
  let entry: InstanceEntry
  let identifier: String
  let storage: InstanceStorage
  let state: InstanceState?
  @ObservedObject var session: RuntimeManager
  @Binding var expanded: Bool
  let counterRefresh: UUID

  private var checksSpaceReturn: Bool {
    expanded && session.runningInstanceID == entry.instance && session.gates.spaceReturn
      && session.instanceFeatures.returnFreeSpace
  }

  private var summary: some View {
    Text(storage.summary)
      .accessibilityLabel("\(entry.isolatedName), \(identifier). \(storage.summary)")
  }

  var body: some View {
    if let state {
      DisclosureGroup(isExpanded: $expanded) {
        row("Android data", storage.data)
        row("System images", storage.system)
        if state.previous != nil {
          row("Kept for going back", storage.kept)
        }
        row("Other files", storage.other)
        setting
        if checksSpaceReturn, let notice = session.spaceReturnNotice {
          Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        sharingNote
      } label: {
        summary
      }
      .task(id: checksSpaceReturn ? counterRefresh : nil) {
        guard checksSpaceReturn, session.spaceReturnNotice == nil else { return }
        _ = try? await session.engineStats()
      }
    } else {
      summary
      setting
      sharingNote
    }
  }

  @ViewBuilder private var setting: some View {
    if entry.record?.setting("features", as: InstanceFeatures.self)?.returnFreeSpace == true {
      Text("This instance is set to return unused space to this Mac.")
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder private var sharingNote: some View {
    if let note = storage.sharingNote {
      Text(note).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func row(_ name: String, _ size: InstanceStorage.Size) -> some View {
    LabeledContent(name, value: size.onDisk)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(name)
      .accessibilityValue(size.onDisk)
  }
}

/// Shown on the Runtime page for as long as an update waits, and afterwards to
/// say how it ended.
struct UpdateSection: View {
  @ObservedObject var session: RuntimeManager
  @ObservedObject var updates: InstanceUpdates

  var body: some View {
    if updates.inUse {
      Section {
        Text(InstanceText.inUse).fixedSize(horizontal: false, vertical: true)
        Button(InstanceText.checkAgain, action: updates.refresh)
          .disabled(!session.canChangeInstance)
      }
    } else if updates.isWaiting || updates.notice != nil {
      Section {
        VStack(alignment: .leading, spacing: 8) {
          if updates.isWaiting {
            Label("An Android update is waiting", systemImage: "arrow.triangle.2.circlepath")
              .font(.callout.weight(.semibold))
            // A slow start changes the text without any event, so look again.
            TimelineView(.periodic(from: .now, by: 5)) { _ in
              if let stage = updates.stage { Text(UpdateText.stage(stage)) }
            }
            if let version = updates.snapshot?.record.waiting?.version,
              let previous = updates.snapshot?.record.release?.version
            {
              Text("Android \(version) replaces \(previous).").foregroundStyle(.secondary)
            }
          }
          if let notice = updates.notice {
            // It stays through the restart that follows a way back.
            DismissibleNotice(text: notice, dismiss: updates.dismissNotice)
          }
          if updates.isWaiting {
            Button(UpdateText.goBackCommand, action: updates.goBack)
              .disabled(
                session.selectingInstance || updates.previousTooOld || updates.busy || updates.flow.isGoingBack
                  || session.phase == .stopping)
            if updates.previousTooOld {
              if updates.notice != UpdateText.previousTooOld { Text(UpdateText.previousTooOld) }
            } else {
              Text(UpdateText.goBackWarning).font(.callout).foregroundStyle(.secondary)
            }
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 4)
      }
    }
  }
}

private struct DismissibleNotice: View {
  let text: String
  let dismiss: @MainActor () -> Void

  var body: some View {
    HStack(alignment: .top) {
      Text(text)
      Spacer()
      Button("Dismiss", action: dismiss).controlSize(.small)
    }
  }
}

struct IdentitySection: View {
  @ObservedObject var updates: InstanceUpdates

  var body: some View {
    if updates.identity.pending != nil {
      Section {
        DismissibleNotice(text: IdentityNotice.text, dismiss: updates.dismissIdentityNotice)
          .disabled(updates.inUse)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.vertical, 4)
      }
    }
  }
}

/// What Android is doing while it starts, from the image's milestones. An image
/// from before them says nothing, and the text then stays as it was.
struct StartProgress: View {
  @ObservedObject var updates: InstanceUpdates
  let fallback: String

  var body: some View {
    Text(text).font(.callout).foregroundStyle(.secondary)
  }

  private var text: String {
    let seen = updates.milestones
    if seen.contains(.boot) {
      return seen.contains(.unlock)
        ? "Android has started. Waiting for its apps."
        : "Android has started. Unlock it in the Android System window."
    }
    if seen.contains(.data) { return "Android is starting. Its data disk is open." }
    if seen.contains(.start) { return "Android is starting." }
    return fallback
  }
}

struct DataDiskRow<NewDisk: View>: View {
  let disk: AndroidStorage.DataDisk
  @ViewBuilder let newDisk: () -> NewDisk

  var body: some View {
    switch disk {
    case .new:
      newDisk()
    case .capacity(let bytes):
      LabeledContent("Storage for apps and data", value: InstanceStorage.formatted(bytes))
      Text("Android adds system files to this capacity and rounds up the total. It can show the difference as used space.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    case .checking:
      LabeledContent("Storage for apps and data", value: "Checking…")
    case .preparing:
      LabeledContent("Storage for apps and data", value: "Preparing…")
    case .unavailable:
      LabeledContent("Storage for apps and data", value: "Unavailable")
    }
  }
}
