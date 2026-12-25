import Synchronization
import Testing

@testable import EngineClient

@Suite("Who may answer as the engine")
struct EnginePeerRuleTests {
  private static let me: Int32 = 100
  private static let manager: Int32 = 200
  private static let engine: Int32 = 300
  private static let attacker: Int32 = 666

  private func rule(engineStartedBy starter: Int32?) -> EnginePeerRule {
    EnginePeerRule(
      ownID: Self.me, parent: { $0 == Self.engine ? starter : nil },
      isManager: { $0 == Self.manager })
  }

  @Test func theManagerAcceptsOnlyAnEngineItStarted() {
    #expect(rule(engineStartedBy: Self.me).accepts(Self.engine))
    // Its own process, or one that has ended, isn't a child.
    #expect(!rule(engineStartedBy: Self.me).accepts(Self.me))
    #expect(!rule(engineStartedBy: nil).accepts(Self.engine))
  }

  @Test func aLauncherAcceptsOnlyAnEngineThatItsManagerStarted() {
    #expect(rule(engineStartedBy: Self.manager).accepts(Self.engine))
    // The engine itself can be genuine. Its starter is what counts.
    #expect(!rule(engineStartedBy: Self.attacker).accepts(Self.engine))
  }

  @Test func anEngineThatOutlivedItsManagerIsRefused() {
    let anyone = EnginePeerRule(ownID: Self.me, parent: { _ in 1 }, isManager: { _ in true })
    #expect(!anyone.accepts(Self.engine))
  }

  @Test func aManagerThatEndsDuringTheCheckIsRefused() {
    let answers = Mutex([Self.manager, 1])
    let rule = EnginePeerRule(
      ownID: Self.me, parent: { _ in answers.withLock { $0.removeFirst() } },
      isManager: { _ in true })
    #expect(!rule.accepts(Self.engine))
  }

  @Test func aRunningEngineIsAcceptedOnlyWhenItWasChosen() {
    #expect(rule(engineStartedBy: Self.attacker).accepts(Self.engine, isAttached: true))
    #expect(!rule(engineStartedBy: nil).accepts(Self.engine, isAttached: true))
  }
}
