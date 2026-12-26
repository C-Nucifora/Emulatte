import AppKit
import Combine
import PlayerCore

protocol GameDataSource: Sendable {
  func listObb(package: String) async throws -> [GuestObbFile]
  func removeObb(package: String, name: String) async throws
}

extension GuestClient: GameDataSource {}

@MainActor
final class AppGameData: ObservableObject {
  @Published private(set) var files: [GuestObbFile] = []
  @Published private(set) var message: String?

  static func confirmation(name: String, app: String) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "Remove “\(name)”?"
    alert.informativeText =
      "\(app) may download this data again or stop working until you reinstall the game."
    alert.addActions(destructive: "Remove")
    return alert
  }

  func refresh(package: String, guest: any GameDataSource) async {
    do {
      files = try await guest.listObb(package: package)
      message = nil
    } catch GuestError.rejected("unknown operation") {
      // Older guests can still show the rest of App Info.
      files = []
      message = nil
    } catch {
      files = []
      message = Self.recovery(error)
    }
  }

  func canRemove(running: Bool) -> Bool {
    if running { message = "Quit the game, then try removing the file again." }
    return !running
  }

  func remove(_ file: GuestObbFile, package: String, guest: any GameDataSource, running: Bool) async {
    guard !Task.isCancelled, files.contains(file), canRemove(running: running) else { return }
    var failure: (any Error)?
    do {
      try await guest.removeObb(package: package, name: file.name)
    } catch {
      failure = error
    }
    // A file can disappear before removal, or the reply can be lost after it.
    guard !Task.isCancelled else { return }
    await refresh(package: package, guest: guest)
    if let failure, message == nil {
      message = files.contains { $0.name == file.name }
        ? Self.recovery(failure)
        : "The file is already gone. Check the updated list before removing another file."
    }
  }

  private static func recovery(_ error: any Error) -> String {
    switch error {
    case GuestError.gameDataRefused:
      "In Android Settings, allow Emulatte Guest Service to install unknown apps, then restart Android."
    case GuestError.gameDataNeedsRestart:
      "Restart Android to give Emulatte access to game data."
    case GuestError.locked:
      "Unlock Android in the Android System window, then reopen App Info."
    default:
      "Android couldn’t confirm the game data. Reopen App Info to check the files and try again."
    }
  }
}
