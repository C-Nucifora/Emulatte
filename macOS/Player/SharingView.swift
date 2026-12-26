import SwiftUI

struct SharingView: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @ObservedObject var notifications: NotificationRelay

  var body: some View {
    Form {
      LocalNetworkSection(session: session)
      AndroidAccessibilitySection(model: model, session: session)
      FileTransferSection(transfers: model.transfers, model: model, session: session)
      SharedFolderSection(folder: model.sharedFolder, session: session)
      ClipboardSection(sync: session.clipboard, session: session)
      if session.gates.camera {
        CameraSection(session: session, camera: session.camera)
      }
      Section {
        Toggle(
          isOn: Binding(
            get: { session.microphone.chosen },
            set: { session.microphone.set($0) }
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
          "While this is on, Android does not pause by itself. That uses more battery and memory."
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
    session.ownsEngine && !session.microphone.busy
      && (session.ready || (session.phase == .paused && session.microphone.chosen))
  }

  private var microphoneStatus: String {
    if session.settings.mode == .attach { return "Available with the local engine only." }
    return session.microphone.status
  }

  private var notificationStatus: String {
    if session.settings.mode == .attach { return "Available with the local engine only." }
    if session.phase == .paused { return "Resume Android to receive notifications." }
    return notifications.status
  }
}

private struct LocalNetworkSection: View {
  @ObservedObject var session: RuntimeManager

  var body: some View {
    let message = session.gates.localNetworkMessage(
      allowed: session.instanceFeatures.allowLocalNetwork)
    Section {
      if !session.hasControl {
        Text("Emulatte checks for local network controls when it connects to the engine.")
      } else if !session.gates.localNetworkGuard {
        Text(message)
      } else if !session.ownsEngine {
        Text("The person who started this engine controls local network access.")
      } else {
        Toggle("Allow Android apps to reach your local network", isOn: Binding(
          get: { session.instanceFeatures.allowLocalNetwork },
          set: session.setLocalNetwork
        ))
        .toggleStyle(.switch)
        .accessibilityIdentifier("allowLocalNetwork")
      }
    } header: {
      Text("Local network")
    } footer: {
      if session.hasControl && session.ownsEngine && session.gates.localNetworkGuard {
        Text(message)
      }
    }
  }
}

private struct ClipboardSection: View {
  @ObservedObject var sync: ClipboardSync
  @ObservedObject var session: RuntimeManager

  var body: some View {
    Section {
      Toggle("Sync plain text", isOn: Binding(get: { sync.enabled }, set: sync.setEnabled))
        .toggleStyle(.switch)
        .disabled(!sync.supported || (!session.ready && !sync.enabled))
    } header: {
      Text("Clipboard")
    } footer: {
      if !sync.supported {
        Text("This Android image supports manual copying only.")
      } else {
        Text(
          "Text copied in Android replaces your Mac clipboard while an Android window is in front and for one second after you switch away. Mac text goes to Android when you switch to an Emulatte window, or copy while one is active. Text you copied before turning this on or starting Android stays on the Mac. Private clips stay on their device."
        )
        if session.settings.mode == .attach {
          Text("Turn this on again each time you connect to a running engine.")
        }
      }
      Text("To copy once, use the Edit menu in an Android window.")
    }
  }
}
