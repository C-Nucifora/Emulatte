import AppKit
import PlayerCore
import SwiftUI

struct InstancePicker: View {
  @ObservedObject var session: RuntimeManager
  @ObservedObject var updates: InstanceUpdates
  @State private var entries: [InstanceEntry] = []
  @State private var reload = UUID()

  private struct ListKey: Equatable {
    let selected: UUID?
    let ready: Bool
    let reload: UUID
  }

  private var selected: UUID? { session.settings.selection?.id }

  var body: some View {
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
        ForEach(entries) { entry in
          Text(title(entry)).tag(entry.instance)
        }
      }
      .pickerStyle(.menu)
      .disabled(entries.isEmpty)
      .accessibilityIdentifier("android-instance")
      .help("Choose the Android instance and data disk to start")
      if session.selectingInstance {
        ProgressView("Checking Android instance…").controlSize(.small)
      } else if selected != nil {
        Button("Set Up Another Android…") { session.chooseImages(nil) }
      }
    }.disabled(!session.canChangeInstance)
    .task(id: ListKey(selected: selected, ready: session.canChangeInstance, reload: reload)) {
      let found = await Task.detached {
        InstanceStore().entries().filter { $0.instance != nil }
      }.value
      guard !Task.isCancelled else { return }
      entries = found
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      reload = UUID()
    }
    .onChange(of: updates.snapshot?.record) { reload = UUID() }
  }

  private func title(_ entry: InstanceEntry) -> String {
    let version = entry.record?.waiting?.version ?? entry.record?.release?.version
    let detail = entry.record == nil ? "No readable record" : version
    let name = detail.map { "\(entry.name) · \($0)" } ?? entry.name
    return "\(name) · \(entry.folder.lastPathComponent.prefix(8))"
  }
}

/// Shown on the Runtime page for as long as an update waits, and afterwards to
/// say how it ended.
struct UpdateSection: View {
  @ObservedObject var session: RuntimeManager
  @ObservedObject var updates: InstanceUpdates

  var body: some View {
    if updates.isWaiting || updates.notice != nil {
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
            HStack(alignment: .top) {
              Text(notice)
              Spacer()
              // It stays through the restart that follows a way back.
              Button("Dismiss", action: updates.dismissNotice).controlSize(.small)
            }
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

/// The size of the data disk, which the engine knows once the instance exists.
struct DataDiskRow<NewDisk: View>: View {
  @ObservedObject var updates: InstanceUpdates
  @ViewBuilder let newDisk: () -> NewDisk

  var body: some View {
    if let bytes = updates.snapshot?.state.dataSize {
      LabeledContent(
        "Data disk",
        value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary))
    } else {
      newDisk()
    }
  }
}
