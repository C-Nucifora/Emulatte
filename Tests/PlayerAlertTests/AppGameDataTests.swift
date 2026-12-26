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

    private var listingError: GuestError?

    func failList(_ error: GuestError) { listingError = error }
    func replaceFiles(_ json: String) throws {
      files = try JSONDecoder().decode([GuestObbFile].self, from: Data(json.utf8))
    }

    func listObb(package: String) throws -> [GuestObbFile] {
      requests.append("list " + package)
      if let listingError { throw listingError }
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
    let alert = AppGameData.confirmation(name: "patch.obb")
    #expect(alert.informativeText.contains("patch.obb"))
    #expect(alert.informativeText.contains("Android System"))
    #expect(alert.informativeText.contains("cannot be undone"))
    #expect(alert.informativeText.contains("reinstall"))
    #expect(alert.buttons.map(\.title) == ["Remove", "Cancel"])
    #expect(alert.buttons[0].hasDestructiveAction)
    #expect(alert.window.defaultButtonCell == nil)
    #expect(alert.window.initialFirstResponder === alert.buttons[1])
  }

  @Test func cleansOnlyTheDisplayedFileName() async throws {
    _ = NSApplication.shared
    let guest = try Guest()
    try await guest.replaceFiles(#"[{"name":"one\n\u202etwo\u2069.obb","size":23}]"#)
    let data = AppGameData()
    await data.refresh(package: "com.game", guest: guest)
    let file = try #require(data.files.first)
    let alert = AppGameData.confirmation(name: file.name)
    #expect(alert.informativeText.contains("“\u{2068}one two.obb\u{2069}”"))
    #expect(!alert.informativeText.contains("\u{202e}"))
    await data.remove(file, package: "com.game", guest: guest, running: false)
    #expect(await guest.requests.contains("remove com.game one\n\u{202e}two\u{2069}.obb"))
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
    #expect(await guest.requests == [
      "list com.game", "list com.game", "remove com.game main.obb", "list com.game",
    ])
    #expect(data.files.map(\.name) == ["patch.obb"])
    #expect(data.message == nil)
  }

  @Test func hidesListFailuresUntilGameDataIsKnown() async throws {
    for error in [GuestError.locked, .gameDataRefused, .gameDataNeedsRestart, .invalidReply] {
      let guest = try Guest()
      await guest.failList(error)
      let data = AppGameData()
      await data.refresh(package: "com.app", guest: guest)
      #expect(data.files.isEmpty)
      #expect(data.message == nil)
    }

    let guest = try Guest()
    let data = AppGameData()
    await data.refresh(package: "com.game", guest: guest)
    let file = try #require(data.files.first)
    await guest.failList(.locked)
    await data.remove(file, package: "com.game", guest: guest, running: false)
    #expect(data.files.first == file)
    #expect(data.message?.contains("Get Info") == true)
    #expect(await guest.requests == ["list com.game", "list com.game"])
  }

  @Test func failedRecheckNeverRemovesGameData() async throws {
    let guest = try Guest()
    let data = AppGameData()
    await data.refresh(package: "com.game", guest: guest)
    let files = data.files
    await guest.failList(.replyTooLarge)
    await data.remove(try #require(files.first), package: "com.game", guest: guest, running: false)
    #expect(data.files == files)
    #expect(data.message == GuestError.replyTooLarge.localizedDescription)
    #expect(await guest.requests == ["list com.game", "list com.game"])
  }

  @Test func leavesAReplacementFileAloneAndShowsItsNewSize() async throws {
    let guest = try Guest()
    let data = AppGameData()
    await data.refresh(package: "com.game", guest: guest)
    let file = try #require(data.files.first)
    try await guest.replaceFiles(#"[{"name":"main.obb","size":23}]"#)
    await data.remove(file, package: "com.game", guest: guest, running: false)
    #expect(data.files.first?.size == 23)
    #expect(data.message?.contains("changed") == true)
    #expect(await guest.requests == ["list com.game", "list com.game"])
  }

  @Test func distinguishesMissingFilesFromRefusedAccess() async throws {
    let data = AppGameData()
    let guest = try Guest()
    await data.refresh(package: "com.game", guest: guest)
    let file = try #require(data.files.first)
    try await guest.removeObb(package: "com.game", name: file.name)
    await data.remove(file, package: "com.game", guest: guest, running: false)
    #expect(data.message?.contains("already gone") == true)
    #expect(await guest.requests == ["list com.game", "remove com.game main.obb", "list com.game"])
    #expect(data.files.map(\.name) == ["patch.obb"])

    let denied = try Guest(refusal: .gameDataRefused)
    await data.refresh(package: "com.game", guest: denied)
    await data.remove(file, package: "com.game", guest: denied, running: false)
    #expect(data.files.count == 2)
    #expect(data.message?.contains("Android Settings") == true)
  }
}
