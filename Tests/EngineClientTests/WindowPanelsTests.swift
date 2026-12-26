import Synchronization
import Testing

@testable import EngineClient

@Suite("Window panels", .timeLimit(.minutes(1)))
struct WindowPanelsTests {
  /// Holds every release until the test allows it.
  private final class Engine: Sendable {
    private let state = Mutex<(released: [WindowLease], open: Bool)>(([], false))
    var released: [WindowLease] { state.withLock { $0.released } }

    func allow() { state.withLock { $0.open = true } }

    @Sendable func release(_ lease: WindowLease) async {
      state.withLock { $0.released.append(lease) }
      while !state.withLock({ $0.open }) { await Task.yield() }
    }
  }

  @Test func aLinkKeepsItsPanelAndNumber() async {
    let engine = Engine()
    let panels = WindowPanels<String>(release: engine.release)
    #expect(await panels.lease(of: "a") == nil)
    #expect(await panels.fix(3, for: "a") == WindowLease(display: 3, number: 1))
    #expect(await panels.fix(3, for: "a") == WindowLease(display: 3, number: 1))
    #expect(await panels.fix(4, for: "a") == nil)
    #expect(await panels.fix(4, for: "b") == WindowLease(display: 4, number: 2))
    #expect(await panels.lease(of: "a") == WindowLease(display: 3, number: 1))
    #expect(engine.released.isEmpty)
  }

  @Test func theNextWindowWaitsUntilTheLastOneHasEnded() async throws {
    let engine = Engine()
    let panels = WindowPanels<String>(release: engine.release)
    let old = try #require(await panels.fix(1, for: "old"))
    let got = Mutex(false)
    // The new launcher can ask before the manager hears that the old one is gone.
    let next = Task {
      let lease = await panels.fix(1, for: "new")
      got.withLock { $0 = true }
      return lease
    }
    while engine.released.isEmpty { await Task.yield() }
    #expect(await panels.lease(of: "old") == nil)
    let closing = Task { await panels.close("old") }
    try await Task.sleep(for: .milliseconds(20))
    #expect(!got.withLock { $0 })
    engine.allow()
    await closing.value
    #expect(await next.value == WindowLease(display: 1, number: 2))
    #expect(engine.released == [old])
  }

  @Test func onlyOneOfTwoWaitingLinksKeepsThePanel() async throws {
    let engine = Engine()
    engine.allow()
    let panels = WindowPanels<String>(release: engine.release)
    _ = await panels.fix(1, for: "old")
    async let one = panels.fix(1, for: "one")
    async let two = panels.fix(1, for: "two")
    let leases = [await one, await two].compactMap(\.self)
    #expect(Set(leases.map(\.number)).count == leases.count)
    let held = [await panels.lease(of: "one"), await panels.lease(of: "two")].compactMap(\.self)
    #expect(held.count == 1)
    #expect(held.first?.number == leases.map(\.number).max())
  }

  @Test func aLinkThatClosedWhileItWaitedGetsNothing() async {
    let engine = Engine()
    let panels = WindowPanels<String>(release: engine.release)
    _ = await panels.fix(1, for: "old")
    let next = Task { await panels.fix(1, for: "new") }
    while engine.released.isEmpty { await Task.yield() }
    await panels.close("new")
    engine.allow()
    #expect(await next.value == nil)
    #expect(await panels.fix(1, for: "later")?.display == 1)
  }
}
