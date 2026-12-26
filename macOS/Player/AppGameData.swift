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

  static func confirmation(name: String) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = "Remove this game data?"
    alert.informativeText = """
      Close the game on your Mac and in Android System before removing “\(InstanceText.isolatedFileName(name))”.

      This cannot be undone. The game may download the data again or stop working until you reinstall it.
      """
    alert.addActions(destructive: "Remove")
    return alert
  }

  func refresh(package: String, guest: any GameDataSource) async {
    do {
      files = try await guest.listObb(package: package)
      message = nil
    } catch {
      // Get Info asks about every app. A failed first list says nothing about game data.
      if case GuestError.replyTooLarge = error {
        let previous = files.isEmpty ? "" : " The files shown are from the last successful check."
        message = "The game data list was too large." + previous + " Close this window and choose Get Info again."
      } else if !files.isEmpty {
        message = Self.recovery(error)
      }
    }
  }

  func canRemove(running: Bool) -> Bool {
    if running { message = "Quit the game on your Mac and close it in Android System, then try again." }
    return !running
  }

  private static let gone =
    "The file is already gone. Check the updated list before removing another file."

  private func fileNamed(_ name: String) -> GuestObbFile? {
    files.first { $0.name.utf8.elementsEqual(name.utf8) }
  }

  func remove(
    _ file: GuestObbFile, package: String, guest: any GameDataSource, running: @autoclosure () -> Bool
  ) async {
    guard !Task.isCancelled, fileNamed(file.name)?.size == file.size,
      canRemove(running: running()) else { return }
    // Recheck the exact name and size the person saw. The guest deletes by name alone.
    await refresh(package: package, guest: guest)
    guard !Task.isCancelled, message == nil else { return }
    guard let current = fileNamed(file.name) else {
      message = Self.gone
      return
    }
    guard current.size == file.size else {
      message = "The file changed. Check its new size before trying again."
      return
    }
    guard canRemove(running: running()) else { return }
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
      message = fileNamed(file.name) == nil ? Self.gone : Self.recovery(failure)
    }
  }

  private static func recovery(_ error: any Error) -> String {
    switch error {
    case GuestError.gameDataRefused:
      "In Android Settings, allow Emulatte Guest Service to install unknown apps, then restart Android."
    case GuestError.gameDataNeedsRestart:
      "Restart Android to give Emulatte access to game data."
    case GuestError.locked:
      "Unlock Android in the Android System window, then choose Get Info again."
    default:
      "Android couldn’t confirm the game data. Choose Get Info again to check the files."
    }
  }
}
