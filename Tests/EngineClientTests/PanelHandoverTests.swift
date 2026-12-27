#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

@testable import EngineClient

/// The manager unplugs a closed window's panel over its own connection. The
/// engine doesn't order that against the records on its channel, so the panel may
/// only change hands once the engine has answered.
@Suite("Handing a panel over", .timeLimit(.minutes(1)), .endsAtTimeLimit)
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
      atTimeLimit { [control] in control.close() }
    }

    func answerNext() throws {
      let line = try readLine(from: end.descriptor)
      log.withLock { $0.append(line) }
      try writeAll(Data("ok\n".utf8), to: end.descriptor)
    }
    var socket: Int32 { end.descriptor }
    func stop() { end.close() }
  }

  /// No time passes for the watch, unless a test brings one with a clock it moves.
  private func panels(
    _ engine: SlowEngine, watch: AnswerWatch = AnswerWatch(later: ManualTime().later)
  ) async -> WindowPanels<String> {
    engine.control.report(to: watch)
    let panels = WindowPanels<String>(isStalled: { watch.isStalled }) {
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
    #expect(try await panels.fix(3, for: "a", within: .seconds(1000)).number == 1)
    let closing = Task { await panels.close("a") }
    while await panels.unavailable.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    await #expect(throws: LinkRefusal.panelBusy) {
      _ = try await panels.fix(3, for: "b", within: .milliseconds(100))
    }
    // The next launcher is told to take another one.
    #expect(await panels.unavailable == [3])
    // The engine catches up. Only then is the panel free.
    try await onOwnThread(endedBy: engine.socket) {
      try engine.answerNext()
      try engine.answerNext()
    }
    try await unlessCancelled { await closing.value }
    #expect(await panels.unavailable.isEmpty)
    #expect(try await panels.fix(3, for: "b", within: .seconds(1000)).number == 2)
    engine.log.withLock { $0.append("window b opens") }
    #expect(engine.log.withLock { $0 } == ["touch 3", "display 3 off", "window b opens"])
  }

  /// The engine never answers. That panel is lost for the session, and no other.
  @Test func aSilentEngineCostsOnePanel() async throws {
    let engine = try SlowEngine()
    let panels = await panels(engine)
    _ = try await panels.fix(3, for: "a", within: .seconds(1000))
    let closing = Task { await panels.close("a") }
    while await panels.unavailable.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    #expect(try await panels.fix(4, for: "c", within: .seconds(1000)).display == 4)
    await #expect(throws: LinkRefusal.panelBusy) {
      _ = try await panels.fix(3, for: "b", within: .milliseconds(50))
    }
    // The end of the session ends the wait too.
    engine.stop()
    try await unlessCancelled { await closing.value }
  }

  /// The reviewer's run: one unplug stalls, and the other fourteen windows close.
  @Test func oneStalledUnplugIsAStalledSessionAndNotFifteenLostPanels() async throws {
    let engine = try SlowEngine()
    defer { engine.stop() }
    let news = Mutex<[Bool]>([])
    let time = ManualTime()
    let watch = AnswerWatch(later: time.later) { operation in
      news.withLock { $0.append(operation != nil) }
    }
    let panels = await panels(engine, watch: watch)
    for number in 1...15 {
      await panels.add("w\(number)")
      _ = try await panels.fix(number, for: "w\(number)", within: .seconds(1000))
    }
    var closing = [Task { await panels.close("w1") }]
    try await time.started(1, of: LinkLimits.engineAnswers)
    time.pass(LinkLimits.engineAnswers - ManualTime.tick)
    #expect(!watch.isStalled)
    time.pass(ManualTime.tick)
    #expect(watch.isStalled)
    // Refused at once with the truth, whichever panel it wants. A wait would last
    // longer than this suite may.
    for display in [1, 2] {
      await #expect(throws: LinkRefusal.engineStalled) {
        _ = try await panels.fix(display, for: "a", within: .seconds(1000))
      }
    }
    // Open windows go on, and asking for their own panel again still works.
    #expect(try await panels.fix(2, for: "w2").number == 2)
    #expect(try await panels.run(for: "w2") { $0.display } == 2)
    // All the others close. They queue behind the first.
    for number in 2...15 { closing.append(Task { await panels.close("w\(number)") }) }
    while await panels.unavailable.count < 15 { try await Task.sleep(for: .milliseconds(1)) }
    #expect(news.withLock { $0 } == [true])
    // The engine catches up.
    try await onOwnThread(endedBy: engine.socket) { for _ in 0..<30 { try engine.answerNext() } }
    for task in closing { try await unlessCancelled { await task.value } }
    #expect(await panels.unavailable.isEmpty)
    #expect(!watch.isStalled)
    #expect(news.withLock { $0 } == [true, false])
    #expect(try await panels.fix(1, for: "a", within: .seconds(1000)).number == 16)
  }

  /// Many windows close at once, and the old panel waits in their queue. It gets its
  /// time again for as long as that moves, but not without end.
  @Test(arguments: [true, false])
  func aNewWindowWaitsWhileTheQueueMoves(ends: Bool) async throws {
    let gate = AsyncStream.makeStream(of: Void.self)
    let time = ManualTime()
    let moves = Mutex(0)
    let panels = WindowPanels<String>(
      moves: { moves.withLock { $0 } }, later: time.later,
      release: { _ in for await _ in gate.stream {} })
    atTimeLimit { gate.continuation.finish() }
    defer { gate.continuation.finish() }
    for link in ["a", "b"] { await panels.add(link) }
    _ = try await panels.fix(3, for: "a")
    let closing = Task { await panels.close("a") }
    let fixing = Task { try await panels.fix(3, for: "b") }
    let rounds = LinkLimits.panelRounds
    for round in 1..<rounds {
      try await time.started(round, of: LinkLimits.panelSettles)
      moves.withLock { $0 += 1 }
      time.pass(LinkLimits.panelSettles)
    }
    try await time.started(rounds, of: LinkLimits.panelSettles)
    if ends {
      gate.continuation.finish()
      #expect(try await outcome(of: fixing).number == 2)
    } else {
      moves.withLock { $0 += 1 }
      time.pass(LinkLimits.panelSettles)
      await #expect(throws: LinkRefusal.panelBusy) { _ = try await outcome(of: fixing) }
      gate.continuation.finish()
    }
    try await unlessCancelled { await closing.value }
  }

  /// The launcher has to be there for the last answer.
  @Test func theLauncherWaitsLongerThanTheManager() {
    let longest = LinkLimits.panelSettles * LinkLimits.panelRounds
    #expect(longest >= PanelChanges.queue)
    #expect(longest + LinkLimits.margin < LinkLimits.panel)
  }

  @Test func aStallDuringAWaitSaysSo() async throws {
    // The engine stops answering once the wait for the old window has begun.
    let isStalled = Mutex(false)
    let answer = Pending<Void>()
    defer { answer.cancel() }
    let time = ManualTime()
    let panels = WindowPanels<String>(
      isStalled: { isStalled.withLock { $0 } }, later: time.later,
      release: { _ in
        isStalled.withLock { $0 = true }
        try? await answer.value()
      })
    for link in ["a", "b"] { await panels.add(link) }
    _ = try await panels.fix(3, for: "a")
    let waiting = Task { try await panels.fix(3, for: "b") }
    atTimeLimit { waiting.cancel() }
    while !isStalled.withLock({ $0 }) || time.limits.isEmpty {
      try await Task.sleep(for: .milliseconds(1))
    }
    time.pass(LinkLimits.panelSettles)
    await #expect(throws: LinkRefusal.engineStalled) { _ = try await waiting.value }
  }
}

extension EngineControl {
  /// The commands of `PanelChanges.unplug`, without its turn or Android's list.
  func unplug(_ display: Int) async -> Bool {
    _ = try? await finish(.touch(display: display, contacts: []))
    return (try? await finish(.displayOff(display))) != nil
  }
}

/// Ends the wait with the test. The task under test listens to that.
private func outcome<Value: Sendable>(of task: Task<Value, any Error>) async throws -> Value {
  try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}
