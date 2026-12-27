import TestSupport
import Testing

@testable import EngineClient

/// The manager can drop a launcher's request or end its link before there is a window.
@MainActor
@Suite("Start of a launcher", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct PanelStartTests {
  private enum Step: Equatable { case open(isLast: Bool), panel(Int), reset }
  @MainActor private final class Launcher {
    var steps: [Step] = []
    /// What happens to each request for a link, and then to each for a panel.
    var links: [EngineError?]
    var panels: [EngineError?]
    var resets = true

    init(links: [EngineError?] = [], panels: [EngineError?] = []) {
      (self.links, self.panels) = (links, panels)
    }

    func start() async throws -> String {
      var last = 0
      return try await PanelStart.run(
        open: { isLast in
          steps.append(.open(isLast: isLast))
          await Task.yield()
          if !links.isEmpty, let error = links.removeFirst() { throw error }
          last += 1
          return last
        },
        panel: { link in
          steps.append(.panel(link))
          await Task.yield()
          if !panels.isEmpty, let error = panels.removeFirst() { throw error }
          return "panel \(link)"
        },
        reset: {
          steps.append(.reset)
          if !resets { throw CancellationError() }
        })
    }
  }

  @Test func aDroppedRequestIsMadeOnceMore() async throws {
    let launcher = Launcher(links: [.disconnected])
    let panel = try await launcher.start()
    #expect(panel == "panel 1")
    #expect(launcher.steps == [.open(isLast: false), .reset, .open(isLast: true), .panel(1)])
  }

  @Test func aLinkThatEndsBeforeThePanelIsReplaced() async throws {
    let launcher = Launcher(panels: [.disconnected])
    let panel = try await launcher.start()
    #expect(panel == "panel 2")
    #expect(
      launcher.steps
        == [.open(isLast: false), .panel(1), .reset, .open(isLast: true), .panel(2)])
  }

  /// Whether both tries fail the same way or not.
  @Test(arguments: [true, false])
  func thereIsNoThirdTry(isDroppedTwice: Bool) async {
    let launcher =
      isDroppedTwice
      ? Launcher(links: [.disconnected, .disconnected])
      : Launcher(links: [.disconnected], panels: [.disconnected])
    await #expect(throws: EngineError.disconnected) { _ = try await launcher.start() }
    #expect(launcher.steps.filter { $0 == .reset }.count == 1)
    #expect(launcher.steps.contains(.open(isLast: true)))
  }

  @Test func aPanelIsTheEndOfIt() async throws {
    let launcher = Launcher()
    let panel = try await launcher.start()
    #expect(panel == "panel 1")
    #expect(launcher.steps == [.open(isLast: false), .panel(1)])
  }

  /// Asking again would only give the same answer, or double a long wait.
  @Test(arguments: [
    EngineError.connectionRefused(result: LinkRefusal.panelBusy.rawValue),
    .noReply(command: "Emulatte"), .untrustedPeer, .closed,
  ])
  func anAnswerIsNotAskedForAgain(_ error: EngineError) async {
    let launcher = Launcher(panels: [error])
    await #expect(throws: error) { _ = try await launcher.start() }
    #expect(launcher.steps == [.open(isLast: false), .panel(1)])
  }

  @Test func nothingIsOpenedOnceAndroidHasStopped() async {
    let launcher = Launcher(links: [.disconnected])
    launcher.resets = false
    await #expect(throws: CancellationError.self) { _ = try await launcher.start() }
    #expect(launcher.steps == [.open(isLast: false), .reset])
  }
}
