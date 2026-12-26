import AccessibilityBridge
import PlayerCore
import SwiftUI

struct AndroidAccessibilitySection: View {
  @ObservedObject var model: LibraryModel
  @ObservedObject var session: RuntimeManager
  @State private var savedSharing: UUID?

  private var stoppedInstance: UUID? {
    guard session.canChangeInstance, session.settings.mode == .managed,
      model.accessibilitySession == nil
    else { return nil }
    return session.settings.selection?.id
  }

  var body: some View {
    if let accessibility = model.accessibilitySession {
      AndroidAccessibilitySettings(access: accessibility)
        .task(id: session.ready) {
          if session.ready { await accessibility.inspectPermission() }
        }
        .id(ObjectIdentifier(accessibility))
    } else {
      Section(RuntimeLabels.accessibility) {
        if let id = stoppedInstance, savedSharing == id {
          Text("Android is stopped. You can withdraw this instance’s saved permission now.")
          Button("Stop Sharing Android Text and Controls") {
            guard stoppedInstance == id else { return }
            AccessibilityConsent.withdraw(managedInstance: id)
            savedSharing = nil
          }
        } else {
          Text("Start Android to manage sharing with VoiceOver and Switch Control.")
        }
      }
      .onChange(of: stoppedInstance, initial: true) {
        savedSharing = stoppedInstance.flatMap { id in
          AccessibilityConsent(managedInstance: id).canTurnOff ? id : nil
        }
      }
    }
  }
}

private struct AndroidAccessibilitySettings: View {
  @ObservedObject var access: AccessibilitySession

  var body: some View {
    Section {
      Text(status)
      if access.canRequest {
        Button("Share Android Text and Controls…") { access.requestPermission() }
      }
      if access.canTurnOff {
        if access.canRequest {
          Button("Withdraw Saved Permission") { access.turnOff() }
        } else {
          Button("Stop Sharing Android Text and Controls") { access.turnOff() }
        }
      }
    } header: {
      Text(RuntimeLabels.accessibility)
    } footer: {
      Text(AccessibilitySession.explanation)
    }
  }

  private var status: String {
    switch access.state {
    case .inactive:
      access.canTurnOff
        ? "Sharing is allowed and will resume when you turn on VoiceOver or Switch Control."
        : "Turn on VoiceOver or Switch Control to choose whether to share Android text and controls."
    case .paused: "Android is paused. Open an app or Android System to continue."
    case .checking: "Checking Android accessibility permission…"
    case .unsupported: "Update Android to share text and controls with this Mac."
    case .unavailable:
      "Android couldn’t confirm sharing permission. Emulatte keeps trying. If this continues, restart Android."
    case .failed: "Android couldn’t confirm sharing permission. Restart Android and try again."
    case .asking: "Waiting for your permission."
    case .off:
      access.canRequest
        ? "Sharing is off for this Android instance."
        : "Sharing is off for this instance until you turn on VoiceOver or Switch Control and allow sharing here."
    case .revoked:
      access.canRequest
        ? "Sharing was turned off in Android, so choose Share Android Text and Controls to allow it again."
        : "Sharing was turned off in Android, so turn on VoiceOver or Switch Control and allow sharing here to resume."
    case .sharing: "Sharing is on for this Android instance and you can stop it here."
    }
  }
}
