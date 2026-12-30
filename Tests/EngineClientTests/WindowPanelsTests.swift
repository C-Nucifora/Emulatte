import Synchronization
import Testing

@testable import EngineClient

extension WindowPanels {
  /// Nil for any refusal.
  fileprivate func take(_ display: Int, for link: Link) async -> WindowLease? {
    try? await fix(display, for: link, within: .seconds(1000))
  }
}

@Suite("Window panels", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct WindowPanelsTests {
  /// Holds every release until the test allows it.
  private final class Engine: Sendable {
    private let state = Mutex<(released: [WindowLease], open: Bool)>(([], false))
    var released: [WindowLease] { state.withLock { $0.released } }

    init() { atTimeLimit { self.allow() } }

    /// Once the panel's release has begun.
    func waitForRelease() async throws {
      while released.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    }

    func allow() { state.withLock { $0.open = true } }

    @Sendable func release(_ lease: WindowLease) async {
      state.withLock { $0.released.append(lease) }
      while !state.withLock({ $0.open }) { await Task.yield() }
    }
  }

  @Test func aLinkKeepsItsPanelAndNumber() async {
    let engine = Engine()
    let panels = WindowPanels<String>(release: engine.release)
    for link in ["a", "b", "old", "new", "one", "two", "later"] { await panels.add(link) }
    #expect(await panels.lease(of: "a") == nil)
    #expect(await panels.take(3, for: "a") == WindowLease(display: 3, number: 1))
    #expect(await panels.take(3, for: "a") == WindowLease(display: 3, number: 1))
    #expect(await panels.take(4, for: "a") == nil)
    #expect(await panels.take(4, for: "b") == WindowLease(display: 4, number: 2))
    #expect(await panels.lease(of: "a") == WindowLease(display: 3, number: 1))
    #expect(engine.released.isEmpty)
  }

  @Test func theNextWindowWaitsUntilTheLastOneHasEnded() async throws {
    let engine = Engine()
    let panels = WindowPanels<String>(release: engine.release)
    for link in ["a", "b", "old", "new", "one", "two", "later"] { await panels.add(link) }
    let old = try #require(await panels.take(1, for: "old"))
    let events = Mutex<[String]>([])
    // The new launcher can ask before the manager hears that the old one is gone.
    let next = Task {
      let lease = await panels.take(1, for: "new")
      events.withLock { $0.append("got") }
      return lease
    }
    atTimeLimit { next.cancel() }
    // The new one waits now, because its request is what began this.
    try await engine.waitForRelease()
    #expect(await panels.lease(of: "old") == nil)
    let closing = Task { await panels.close("old") }
    #expect(await panels.unavailable == [1])
    events.withLock { $0.append("ended") }
    engine.allow()
    try await unlessCancelled { await closing.value }
    #expect(try await unlessCancelled { await next.value } == WindowLease(display: 1, number: 2))
    #expect(events.withLock { $0 } == ["ended", "got"])
    #expect(engine.released == [old])
  }

  @Test func onlyOneOfTwoWaitingLinksKeepsThePanel() async throws {
    let engine = Engine()
    engine.allow()
    let panels = WindowPanels<String>(release: engine.release)
    for link in ["a", "b", "old", "new", "one", "two", "later"] { await panels.add(link) }
    _ = await panels.take(1, for: "old")
    async let one = panels.take(1, for: "one")
    async let two = panels.take(1, for: "two")
    let leases = [await one, await two].compactMap(\.self)
    #expect(Set(leases.map(\.number)).count == leases.count)
    let held = [await panels.lease(of: "one"), await panels.lease(of: "two")].compactMap(\.self)
    #expect(held.count == 1)
    #expect(held.first?.number == leases.map(\.number).max())
  }

  @Test func aLinkThatClosedWhileItWaitedGetsNothing() async throws {
    let engine = Engine()
    let panels = WindowPanels<String>(release: engine.release)
    for link in ["a", "b", "old", "new", "one", "two", "later"] { await panels.add(link) }
    _ = await panels.take(1, for: "old")
    let next = Task { await panels.take(1, for: "new") }
    atTimeLimit { next.cancel() }
    try await engine.waitForRelease()
    try await unlessCancelled { await panels.close("new") }
    engine.allow()
    #expect(try await unlessCancelled { await next.value } == nil)
    #expect(await panels.take(1, for: "later")?.display == 1)
  }

  /// Android's answers, held until the test gives them.
  private final class Lookup: Sendable {
    let started = Mutex(false)
    let answer = Pending<Int>()

    /// Cancelling whoever waits for this isn't enough, because some don't listen.
    init() { atTimeLimit { [answer] in answer.cancel() } }

    func find() async throws -> Int {
      started.withLock { $0 = true }
      return try await answer.value()
    }

    /// Ignores cancellation, as a call that is stuck does.
    func findStubbornly() async throws -> Int {
      started.withLock { $0 = true }
      return try await withCheckedThrowingContinuation { continuation in  // test-wait-ok init cancels the answer.
        answer.whenFinished { continuation.resume(with: $0) }
      }
    }
  }

  /// The reviewer's order: A looks up its display and closes, B wants the panel,
  /// and Android answers with B's display.
  @Test(arguments: [false, true])
  func aLateLookupNeverReachesTheNextWindow(isStuck: Bool) async throws {
    let panels = WindowPanels<String> { _ in }
    await panels.add("a")
    await panels.add("b")
    #expect(await panels.take(3, for: "a")?.number == 1)
    let lookup = Lookup()
    let launched = Mutex<[Int]>([])
    let launch = Task {
      try await panels.run(
        for: "a", looking: { _ in try await isStuck ? lookup.findStubbornly() : lookup.find() },
        then: { display in launched.withLock { $0.append(display) } })
    }
    atTimeLimit { launch.cancel() }
    while !lookup.started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
    let closing = Task { await panels.close("a") }
    if isStuck {
      while await panels.unavailable.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
      await #expect(throws: LinkRefusal.panelBusy) {
        _ = try await panels.fix(3, for: "b", within: .milliseconds(50))
      }
    } else {
      #expect(await panels.take(3, for: "b")?.number == 2)
    }
    lookup.answer.finish(.success(98))
    await #expect(throws: (any Error).self) { try await launch.value }
    try await unlessCancelled { await closing.value }
    #expect(launched.withLock { $0 }.isEmpty)
    // B's own launch works.
    #expect(await panels.take(3, for: "b")?.number == 2)
    try await panels.run(
      for: "b", looking: { _ in 98 }, then: { display in launched.withLock { $0.append(display) } })
    #expect(launched.withLock { $0 } == [98])
  }

  /// Android has A's launch already. Nobody can call it back, so B waits for its
  /// answer, however long that takes.
  @Test func anActionThatHasBegunSettlesBeforeThePanelIsFree() async throws {
    let events = Mutex<[String]>([])
    let panels = WindowPanels<String> { _ in events.withLock { $0.append("released") } }
    await panels.add("a")
    await panels.add("b")
    _ = await panels.take(3, for: "a")
    let android = Lookup()
    let launch = Task {
      try await panels.run(for: "a", looking: { _ in 97 }) { _ in
        _ = try await android.find()
        #expect(!Task.isCancelled)
        events.withLock { $0.append("a launched") }
      }
    }
    atTimeLimit { launch.cancel() }
    while !android.started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
    let closing = Task { await panels.close("a") }
    while await panels.unavailable.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    await #expect(throws: LinkRefusal.panelBusy) {
      _ = try await panels.fix(3, for: "b", within: .milliseconds(50))
    }
    #expect(events.withLock { $0 }.isEmpty)
    android.answer.finish(.success(0))
    try await unlessCancelled { await closing.value }
    _ = try? await launch.value
    #expect(await panels.take(3, for: "b")?.number == 2)
    #expect(events.withLock { $0 } == ["a launched", "released"])
  }

  /// A delivery that has begun is stopped before the panel changes hands.
  @Test func thePanelWaitsForTheOldWindowsWork() async throws {
    let events = Mutex<[String]>([])
    let panels = WindowPanels<String> { _ in events.withLock { $0.append("released") } }
    await panels.add("a")
    await panels.add("b")
    _ = await panels.take(3, for: "a")
    let started = Mutex(false)
    let never = Pending<Void>()
    atTimeLimit { never.cancel() }
    let delivery = Task {
      try await panels.run(for: "a") { _ in
        started.withLock { $0 = true }
        do { try await never.value() } catch {
          events.withLock { $0.append("stopped") }
          throw error
        }
      }
    }
    while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
    #expect(await panels.take(3, for: "b") != nil)
    #expect(events.withLock { $0 } == ["stopped", "released"])
    await #expect(throws: CancellationError.self) { try await delivery.value }
    await #expect(throws: LinkRefusal.noPanel) { try await panels.run(for: "a") { _ in } }
  }

  @Test func aCallerThatGivesUpStopsItsWork() async throws {
    let panels = WindowPanels<String> { _ in }
    await panels.add("a")
    _ = await panels.take(1, for: "a")
    // Ends when it is cancelled. The time limit ends it differently, so that a cancel
    // that never arrives fails this test and doesn't hold it up.
    let never = Pending<Void>()
    atTimeLimit { never.cancel() }
    let work = Task { try await panels.run(for: "a") { _ in try await never.value() } }
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(await panels.lease(of: "a") != nil)
  }

  @Test func aClosedLinkIsForgotten() async throws {
    let panels = WindowPanels<Int> { _ in }
    #expect(await panels.take(1, for: 0) == nil)
    for link in 1...100 {
      await panels.add(link)
      #expect(await panels.take(1, for: link)?.number == UInt32(link))
      try await unlessCancelled { await panels.close(link) }
      #expect(await panels.take(1, for: link) == nil)
    }
    #expect(await panels.linkCount == 0)
  }

  @Test func cancellingADropDuringDisplayLookupSkipsTheOffer() async throws {
    let panels = WindowPanels<String> { _ in }
    await panels.add("a")
    _ = try await panels.fix(3, for: "a")
    let files = DropFiles()
    let drop = files.current
    #expect(files.arrived("one.txt", for: drop))
    #expect(files.arrived("two.txt", for: drop))
    let names = files.end()
    #expect(names == ["one.txt", "two.txt"])
    let lookup = Lookup()
    let offered = Mutex<[String]>([])
    let delivery = Task {
      do {
        try await panels.run(
          for: "a", looking: { _ in try await lookup.findStubbornly() },
          then: { _ in offered.withLock { $0 = names } })
      } catch is CancellationError {
        return
      } catch { Issue.record(error) }
    }
    atTimeLimit { delivery.cancel() }
    files.track(delivery, for: .deliver(text: nil), in: drop)
    while !lookup.started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
    // The window cancels the drop before it gives up the panel.
    files.end()
    lookup.answer.finish(.success(17))
    try await unlessCancelled { await delivery.value }
    #expect(offered.withLock { $0 }.isEmpty)
    #expect(await panels.lease(of: "a") != nil)
    #expect(files.arrived("next.txt", for: files.current))
    #expect(files.end() == ["next.txt"])
  }

  @Test func anImportThatOutlivesItsDropIsNotOffered() {
    let drop = DropFiles()
    let cancelled = Mutex(0)
    let first = drop.current
    drop.onEnd(of: first) { cancelled.withLock { $0 += 1 } }
    #expect(drop.arrived("one.txt", for: first))
    #expect(drop.end() == ["one.txt"] && cancelled.withLock { $0 } == 1)
    // It finished copying after the window or the drop had ended.
    #expect(!drop.arrived("late.txt", for: first))
    drop.onEnd(of: first) { cancelled.withLock { $0 += 1 } }
    #expect(cancelled.withLock { $0 } == 2)
    let second = drop.current
    #expect(second != first && drop.arrived("two.txt", for: second))
    #expect(drop.end() == ["two.txt"])
  }
}
