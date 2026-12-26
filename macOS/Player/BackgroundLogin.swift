import AppKit
import Carbon
import ServiceManagement

@MainActor
enum BackgroundLogin {
  static var launchedAtLogin: Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      event.eventID == AEEventID(kAEOpenApplication)
    else { return false }
    return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
      == OSType(keyAELaunchedAsLogInItem)
  }

  static var enabled: Bool { SMAppService.mainApp.status == .enabled }

  static func remove() async throws {
    let service = SMAppService.mainApp
    if service.status == .enabled || service.status == .requiresApproval {
      try await service.unregister()
    }
  }

  static func setEnabled(_ turningOn: Bool) async {
    guard enabled != turningOn else { return }
    let service = SMAppService.mainApp
    do {
      if turningOn {
        if service.status != .requiresApproval { try service.register() }
      } else {
        try await service.unregister()
      }
      guard enabled != turningOn else { return }
      if service.status == .requiresApproval {
        showError("Allow Emulatte in System Settings under General > Login Items & Extensions.")
      } else {
        showError("macOS could not update the login item. Check that Emulatte is installed and signed.")
      }
    } catch {
      showError(error.localizedDescription)
    }
  }

  private static func showError(_ reason: String) {
    let alert = NSAlert()
    alert.messageText = "Could not change Open at login"
    alert.informativeText = reason
    NSApp.activate()
    alert.runModal()
  }
}
