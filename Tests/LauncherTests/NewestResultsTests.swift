import Testing
import TestSupport

@testable import AppLaunchers

@Suite("Newest results", .timeLimit(.minutes(1)))
@MainActor
struct NewestResultsTests {
  private let results = NewestResults<String, String>()

  @Test func onlyListedPackagesKeepTheirFinishedIcons() async throws {
    try await bounded { @MainActor in
      final class Icon: Sendable {}
      let icons = NewestResults<String, Icon>()
      func icon(_ package: String) async -> Icon? {
        await icons.value(for: package, version: 1, keep: { _ in }, work: { Icon() })
      }
      weak var removed: Icon?
      weak var listed: Icon?
      removed = await icon("notes")
      listed = await icon("maps")
      #expect(removed != nil && listed != nil)
      icons.keep(["maps"])
      #expect(removed == nil)
      #expect(await icon("maps") === listed)
      icons.removeAll()
      #expect(listed == nil)
    }
  }

  @Test(arguments: [false, true])
  func aLateReplyAfterRemovalCannotReplaceANewIcon(disconnect: Bool) async throws {
    let (started, start) = AsyncStream.makeStream(of: Void.self)
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    defer { open.finish() }
    try await bounded { @MainActor in
      var kept: [String] = []
      let old = Task {
        await results.value(for: "app", version: 1, keep: { kept.append($0) }) {
          start.finish()
          // The guest can still reply after cancellation.
          await Task { for await _ in gate {} }.value
          #expect(Task.isCancelled)
          return "old"
        }
      }
      for await _ in started {}
      if disconnect { results.removeAll() } else { results.keep(["maps"]) }
      _ = await results.value(for: "app", version: 1, keep: { kept.append($0) }, work: { "new" })
      open.finish()
      #expect(await old.value == "old")
      #expect(kept == ["new"])
    }
  }

  /// `forgets` is a refresh from a guest that sends no versions.
  @Test(arguments: [false, true]) func anOldResultNeverReplacesANewerOne(forgets: Bool) async throws {
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    defer { open.finish() }
    let (started, signal) = AsyncStream.makeStream(of: Void.self)
    try await bounded { @MainActor in
      var kept: [String] = []
      let old = Task {
        await results.value(for: "app", version: 1, keep: { kept.append($0) }) {
          signal.yield()
          for await _ in gate { break }
          return "old"
        }
      }
      for await _ in started { break }
      if forgets { results.forget("app") }
      let new = await results.value(
        for: "app", version: forgets ? 1 : 2, keep: { kept.append($0) }) { "new" }
      open.yield()
      #expect(await old.value == "old")
      #expect(new == "new")
      #expect(kept == ["new"])
      let again = await results.value(
        for: "app", version: forgets ? 1 : 2, keep: { kept.append($0) }) { "again" }
      #expect(again == "new" && kept == ["new"])
    }
  }

  @Test func failedWorkIsTriedAgain() async throws {
    try await bounded { @MainActor in
      var kept: [String] = []
      let first = await results.value(for: "app", version: 1, keep: { kept.append($0) }) { nil }
      #expect(first == nil && kept.isEmpty)
      let second = await results.value(for: "app", version: 1, keep: { kept.append($0) }) { "icon" }
      #expect(second == "icon" && kept == ["icon"])
    }
  }
}
