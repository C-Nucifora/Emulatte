import Testing

@testable import AppLaunchers

@Suite("Newest results", .timeLimit(.minutes(1)))
@MainActor
struct NewestResultsTests {
  private let results = NewestResults<String, String>()

  /// `forgets` is a refresh from a guest that sends no versions.
  @Test(arguments: [false, true]) func anOldResultNeverReplacesANewerOne(forgets: Bool) async {
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    let (started, signal) = AsyncStream.makeStream(of: Void.self)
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

  @Test func failedWorkIsTriedAgain() async {
    var kept: [String] = []
    let first = await results.value(for: "app", version: 1, keep: { kept.append($0) }) { nil }
    #expect(first == nil && kept.isEmpty)
    let second = await results.value(for: "app", version: 1, keep: { kept.append($0) }) { "icon" }
    #expect(second == "icon" && kept == ["icon"])
  }
}
