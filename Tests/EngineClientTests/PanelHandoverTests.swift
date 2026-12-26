#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Synchronization
import Testing

@testable import EngineClient

/// The manager unplugs a closed window's panel over its own connection. The
/// engine doesn't order that against the records on its channel, so the panel may
/// only change hands once the engine has answered.
@Suite("Handing a panel over", .timeLimit(.minutes(1)))
struct PanelHandoverTests {
  /// The engine's end of the manager's control connection. It reads when told to.
  private final class SlowEngine: Sendable {
    let control: EngineControl
    private let end: OwnedDescriptor
    /// What reached the engine, in its order.
    let log = Mutex<[String]>([])

    init() throws {
      let (own, end) = try OwnedDescriptor.socketPair()
      control = EngineControl(EngineConnection(passed: try #require(own.take())))
      self.end = end
    }

    func answerNext() throws {
      let line = try readLine(from: end.descriptor)
      log.withLock { $0.append(line) }
      #expect(write(end.descriptor, "ok\n", 3) == 3)
    }
    func stop() { end.close() }
  }

  private func panels(
    _ engine: SlowEngine, reclaimLimit: Duration = LinkLimits.reclaim,
    onStall: @escaping @Sendable (Bool) -> Void = { _ in }
  ) async -> WindowPanels<String> {
    let panels = WindowPanels<String>(reclaimLimit: reclaimLimit, onStall: onStall) {
      [control = engine.control] in
      _ = await control.unplug($0.display)
    }
    for link in ["a", "b", "c"] { await panels.add(link) }
    return panels
  }

  /// The reviewer's order: the unplug stalls, the next window asks for the panel,
  /// and the old command arrives after that.
  @Test func aStalledUnplugNeverReachesTheNextWindow() async throws {
    let engine = try SlowEngine()
    defer { engine.stop() }
    let panels = await panels(engine)
    #expect(try await panels.fix(3, for: "a", within: .seconds(5)).number == 1)
    let closing = Task { await panels.close("a") }
    await #expect(throws: LinkRefusal.panelBusy) {
      _ = try await panels.fix(3, for: "b", within: .milliseconds(100))
    }
    // The next launcher is told to take another one.
    #expect(await panels.unavailable == [3])
    // The engine catches up. Only then is the panel free.
    try await Task.detached {
      try engine.answerNext()
      try engine.answerNext()
    }.value
    await closing.value
    #expect(await panels.unavailable.isEmpty)
    #expect(try await panels.fix(3, for: "b", within: .seconds(5)).number == 2)
    engine.log.withLock { $0.append("window b opens") }
    #expect(engine.log.withLock { $0 } == ["touch 3", "display 3 off", "window b opens"])
  }

  /// The engine never answers. That panel is lost for the session, and no other.
  @Test func aSilentEngineCostsOnePanel() async throws {
    let engine = try SlowEngine()
    let panels = await panels(engine)
    _ = try await panels.fix(3, for: "a", within: .seconds(5))
    let closing = Task { await panels.close("a") }
    while await panels.unavailable.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    #expect(try await panels.fix(4, for: "c", within: .milliseconds(100)).display == 4)
    await #expect(throws: LinkRefusal.panelBusy) {
      _ = try await panels.fix(3, for: "b", within: .milliseconds(50))
    }
    // The end of the session ends the wait too.
    engine.stop()
    await closing.value
  }

  /// The reviewer's run: one unplug stalls, and the other fourteen windows close.
  @Test func oneStalledUnplugIsAStalledSessionAndNotFifteenLostPanels() async throws {
    let engine = try SlowEngine()
    defer { engine.stop() }
    let news = Mutex<[Bool]>([])
    let panels = await panels(engine, reclaimLimit: .milliseconds(50)) { isStalled in
      news.withLock { $0.append(isStalled) }
    }
    for number in 1...15 {
      await panels.add("w\(number)")
      _ = try await panels.fix(number, for: "w\(number)", within: .seconds(5))
    }
    var closing = [Task { await panels.close("w1") }]
    while await !panels.isStalled { try await Task.sleep(for: .milliseconds(1)) }
    // Refused at once with the truth, whichever panel it wants, not after a wait.
    let start = SuspendingClock.now
    for display in [1, 2] {
      await #expect(throws: LinkRefusal.engineStalled) {
        _ = try await panels.fix(display, for: "a", within: .seconds(30))
      }
    }
    #expect(SuspendingClock.now - start < .seconds(5))
    // Open windows go on, and asking for their own panel again still works.
    #expect(try await panels.fix(2, for: "w2").number == 2)
    #expect(try await panels.run(for: "w2") { $0.display } == 2)
    // All the others close. They queue behind the first.
    for number in 2...15 { closing.append(Task { await panels.close("w\(number)") }) }
    while await panels.unavailable.count < 15 { try await Task.sleep(for: .milliseconds(1)) }
    #expect(news.withLock { $0 } == [true])
    // The engine catches up.
    try await Task.detached { for _ in 0..<30 { try engine.answerNext() } }.value
    for task in closing { await task.value }
    #expect(await panels.unavailable.isEmpty)
    #expect(await !panels.isStalled)
    #expect(news.withLock { $0 } == [true, false])
    #expect(try await panels.fix(1, for: "a", within: .seconds(5)).number == 16)
  }

  @Test func aStallDuringAWaitSaysSo() async throws {
    let engine = try SlowEngine()
    let panels = await panels(engine, reclaimLimit: .milliseconds(50))
    _ = try await panels.fix(3, for: "a", within: .seconds(5))
    let closing = Task { await panels.close("a") }
    await #expect(throws: LinkRefusal.engineStalled) {
      _ = try await panels.fix(3, for: "b", within: .milliseconds(500))
    }
    engine.stop()
    await closing.value
  }
}
