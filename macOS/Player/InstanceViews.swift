import PlayerCore
import SwiftUI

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
                updates.previousTooOld || updates.busy || updates.flow.isGoingBack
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
