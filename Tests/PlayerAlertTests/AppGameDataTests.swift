import AppKit
import PlayerCore
import Testing

@testable import Emulatte

@MainActor
struct AppGameDataTests {
  private actor Guest: GameDataSource {
    var files: [GuestObbFile]
    var requests: [String] = []
    let refusal: GuestError?

    init(refusal: GuestError? = nil) throws {
      let json = #"[{"name":"main.obb","size":5368709120},{"name":"patch.obb","size":42}]"#
      files = try JSONDecoder().decode([GuestObbFile].self, from: Data(json.utf8))
      self.refusal = refusal
    }

    func listObb(package: String) -> [GuestObbFile] {
      requests.append("list " + package)
      return files
    }

    func removeObb(package: String, name: String) throws {
      requests.append("remove " + package + " " + name)
      if let refusal { throw refusal }
      guard files.contains(where: { $0.name == name }) else {
        throw GuestError.rejected("No such expansion file.")
      }
      files.removeAll { $0.name == name }
    }
  }

  @Test func confirmsOnlyTheNamedFileAndLeavesReturnUnassigned() {
    _ = NSApplication.shared
    let alert = AppGameData.confirmation(name: "patch.obb", app: "Lime")
    #expect(alert.messageText.contains("patch.obb"))
    #expect(alert.informativeText.contains("reinstall"))
    #expect(alert.buttons.map(\.title) == ["Remove", "Cancel"])
    #expect(alert.buttons[0].hasDestructiveAction)
    #expect(alert.window.defaultButtonCell == nil)
    #expect(alert.window.initialFirstResponder === alert.buttons[1])
  }

  @Test func waitsForQuitAndRefreshesAfterRemoval() async throws {
    let data = AppGameData()
    let guest = try Guest()
    await data.refresh(package: "com.game", guest: guest)
    let file = try #require(data.files.first)
    #expect(file.size == 5_368_709_120)
    await data.remove(file, package: "com.game", guest: guest, running: true)
    #expect(data.message?.contains("Quit") == true)
    #expect(await guest.requests == ["list com.game"])
    await data.remove(file, package: "com.game", guest: guest, running: false)
    #expect(await guest.requests == ["list com.game", "remove com.game main.obb", "list com.game"])
    #expect(data.files.map(\.name) == ["patch.obb"])
    #expect(data.message == nil)
  }

  @Test func distinguishesMissingFilesFromRefusedAccess() async throws {
    let data = AppGameData()
    let guest = try Guest()
    await data.refresh(package: "com.game", guest: guest)
    let file = try #require(data.files.first)
    try await guest.removeObb(package: "com.game", name: file.name)
    await data.remove(file, package: "com.game", guest: guest, running: false)
    #expect(data.message?.contains("already gone") == true)
    #expect(data.files.map(\.name) == ["patch.obb"])

    let denied = try Guest(refusal: .gameDataRefused)
    await data.refresh(package: "com.game", guest: denied)
    await data.remove(file, package: "com.game", guest: denied, running: false)
    #expect(data.files.count == 2)
    #expect(data.message?.contains("Android Settings") == true)
  }
}
