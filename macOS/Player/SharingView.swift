import SwiftUI

struct SharingView: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @ObservedObject var notifications: NotificationRelay

  var body: some View {
    Form {
      FileTransferSection(transfers: model.transfers, model: model, session: session)
      SharedFolderSection(folder: model.sharedFolder, session: session)
      Section {
        LabeledContent("Clipboard", value: "Manual")
      } footer: {
        Text(
          "Click inside an Android window and use its Edit menu to copy text between clipboards. The player never watches your clipboard."
        )
      }
      CameraSection(session: session, camera: session.camera)
      Section {
        Toggle(
          isOn: Binding(
            get: { session.microphoneChosen },
            set: { session.setMicrophone($0) }
          )
        ) {
          VStack(alignment: .leading, spacing: 4) {
            Text("Share Mac microphone")
            Text(microphoneStatus)
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .disabled(!canChangeMicrophone)
      } header: {
        Text("Microphone")
      } footer: {
        Text(
          "Android records silence until you turn this on. Sharing stops while Android is paused and continues when you resume. It is off each time Android starts."
        )
      }
      LocationSection(feed: session.location, session: session)
      Section {
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text("Show public Android notifications")
            Text(notificationStatus)
              .font(.callout)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Spacer()
          if notifications.enabled {
            Button("Turn Off") { notifications.disable() }
          } else {
            Button("Turn On…") {
              notifications.enable { try model.showSystem() }
            }.disabled(!session.ready || !session.ownsEngine)
          }
        }
      } header: {
        Text("Notifications")
      } footer: {
        Text(
          "After you allow access on both systems, this Mac can show the app name, title and text of new public notifications. Android grants the listener broad access. The guest filters out private, sensitive and local-only notifications before sending anything to your Mac."
        )
        Text(
          "Turning this off stops mirroring. To revoke Android’s permission too, open Android System and change notification access for Emulatte Guest Service."
        )
      }
    }
    .formStyle(.grouped)
  }

  /// While Android is paused, sharing can be turned off but not on.
  private var canChangeMicrophone: Bool {
    session.ownsEngine && !session.microphoneBusy
      && (session.ready || (session.phase == .paused && session.microphoneChosen))
  }

  private var microphoneStatus: String {
    if session.settings.mode == .attach { return "Available with the local engine only." }
    return session.microphoneStatus
  }

  private var notificationStatus: String {
    if session.settings.mode == .attach { return "Available with the local engine only." }
    if session.phase == .paused { return "Resume Android to receive notifications." }
    return notifications.status
  }
}
