import Foundation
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

/// What `LauncherDelegate` does with its links, without a window. The real one also has to
/// ask at the right moment, which only a Mac can show.
@MainActor
@Suite("Link of a launcher", .timeLimit(.minutes(1)))
struct LauncherLinkHolderTests {
  private final class Link {
    let id: UUID
    init(_ id: UUID) { self.id = id }
  }

  @Test func onlyTheEndOfTheLastLinkEndsTheLauncher() async throws {
    var made: [Link] = []
    var closed: [UUID] = []
    let links = LauncherLinkHolder<Link> { closed.append($0.id) }
    let panel = try await links.start(
      open: { id in
        made.append(Link(id))
        return made[made.count - 1]
      },
      panel: { link in
        if made.count == 1 {
          // The manager ends the first one before there is a panel.
          #expect(!links.endsLauncher(link.id))
          throw EngineError.disconnected
        }
        // From here on there is no other try. The old one's end can still be news.
        #expect(links.endsLauncher(link.id))
        #expect(!links.endsLauncher(made[0].id))
        return "panel"
      }, canRetry: { #expect(closed == [made[0].id]) })
    #expect(panel == "panel")
    #expect(made.count == 2)
    #expect(links.link === made[1])
    #expect(links.endsLauncher(made[1].id))
    links.close()
    #expect(links.link == nil)
    #expect(!links.endsLauncher(made[1].id))
    #expect(closed == made.map(\.id))
  }

  @Test func aFirstLinkWithAPanelCanEndTheLauncher() async throws {
    let links = LauncherLinkHolder<Link> { _ in }
    try await links.start(open: { Link($0) }, panel: { _ in }, canRetry: {})
    let id = try #require(links.link?.id)
    #expect(links.endsLauncher(id))
  }

  /// A dropped request leaves no link to close.
  @Test func aDroppedRequestHasNoLink() async throws {
    var tries = 0
    var closed = 0
    let links = LauncherLinkHolder<Link> { _ in closed += 1 }
    try await links.start(
      open: { id in
        tries += 1
        if tries == 1 { throw EngineError.disconnected }
        return Link(id)
      }, panel: { _ in }, canRetry: { #expect(links.link == nil) })
    #expect(tries == 2)
    #expect(closed == 0)
    #expect(links.link != nil)
  }

  @Test func aLinkThatArrivesAfterCloseGetsNoPanel() async throws {
    let panels = WindowPanels<UUID> { _ in }
    var closed: [UUID] = []
    let links = LauncherLinkHolder<Link> { closed.append($0.id) }
    var asked: UUID?
    await #expect(throws: CancellationError.self) {
      _ = try await links.start(
        open: { id in
          asked = id
          await panels.add(id)
          // The launcher closes before it hears that the manager accepted its link.
          links.close()
          return Link(id)
        },
        panel: { try await panels.fix(4, for: $0.id) }, canRetry: {})
    }
    let id = try #require(asked)
    #expect(await panels.lease(of: id) == nil)
    #expect(links.link == nil)
    #expect(closed == [id])
  }

  @Test(arguments: [
    nil, EngineError.disconnected, .closed,
    .connectionRefused(result: LinkRefusal.noPanel.rawValue),
  ])
  func aLatePanelAnswerCannotUndoAReopen(_ error: EngineError?) async throws {
    var closed: [UUID] = []
    let links = LauncherLinkHolder<Link> { closed.append($0.id) }
    var old: UUID?
    var replacement: Link?
    await #expect(throws: CancellationError.self) {
      try await links.start(
        open: { Link($0) },
        panel: { link in
          old = link.id
          links.close()
          replacement = try await links.start(open: { Link($0) }, panel: { $0 }, canRetry: {})
          if let error { throw error }
        },
        canRetry: {
          Issue.record("Retried a closed link.")
          throw CancellationError()
        })
    }
    let current = try #require(replacement)
    #expect(links.link === current)
    #expect(links.endsLauncher(current.id))
    let first = try #require(old)
    #expect(closed == [first])
  }

  @Test func closingDuringRetryStopsTheSecondRequest() async {
    var attempts = 0
    let links = LauncherLinkHolder<Link> { _ in }
    await #expect(throws: CancellationError.self) {
      try await links.start(
        open: { _ in
          attempts += 1
          throw EngineError.disconnected
        }, panel: { _ in }, canRetry: { links.close() })
    }
    #expect(attempts == 1)
  }

  @Test(arguments: [true, false])
  func reopeningWhileWaitingForTheFirstLink(disconnects: Bool) async throws {
    var closed: [UUID] = []
    let links = LauncherLinkHolder<Link> { closed.append($0.id) }
    var old: UUID?
    var replacement: Link?
    await #expect(throws: CancellationError.self) {
      try await links.start(
        open: { id in
          old = id
          replacement = try await links.start(open: { Link($0) }, panel: { $0 }, canRetry: {})
          if disconnects { throw EngineError.disconnected }
          return Link(id)
        },
        panel: { _ in Issue.record("Requested a panel for the old link.") },
        canRetry: { throw CancellationError() })
    }
    let current = try #require(replacement)
    let first = try #require(old)
    #expect(links.link === current)
    #expect(links.endsLauncher(current.id))
    #expect(closed == (disconnects ? [] : [first]))
  }

  @Test(arguments: [true, false])
  func cancellationClosesOnlyThePendingLink(whileOpening: Bool) async {
    var closed: [UUID] = []
    var requested: [UUID] = []
    var panels = 0
    let links = LauncherLinkHolder<Link> { closed.append($0.id) }
    let pending = Task {
      try await links.start(
        open: { id in
          requested.append(id)
          if whileOpening { withUnsafeCurrentTask { $0?.cancel() } }
          return Link(id)
        },
        panel: { _ in
          panels += 1
          withUnsafeCurrentTask { $0?.cancel() }
        }, canRetry: { Issue.record("Retried a cancelled start.") })
    }
    await #expect(throws: CancellationError.self) { try await pending.value }
    #expect(requested.count == 1)
    #expect(closed == requested)
    #expect(panels == (whileOpening ? 0 : 1))
    #expect(links.link == nil)
  }
}
