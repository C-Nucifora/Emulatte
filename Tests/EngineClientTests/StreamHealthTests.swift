import EngineClient
import Testing

@Suite("Stream health")
struct StreamHealthTests {
  private let start = ContinuousClock.now

  @Test func aShortGapStaysQuiet() {
    var health = StreamHealth()
    health.open(at: start)
    let dropped = start + .seconds(60)
    let first = health.fail(at: dropped)
    let last = health.fail(at: dropped + .seconds(2.9))
    #expect(!first)
    #expect(!last)
  }

  @Test func acceptingAndDroppingCountsAsFailing() {
    var health = StreamHealth()
    var reports: [Bool] = []
    // The engine takes each connection and drops it a moment later.
    for attempt in 0..<20 {
      let now = start + .milliseconds(200 * attempt)
      health.open(at: now)
      reports.append(health.fail(at: now + .milliseconds(50)))
    }
    #expect(reports.prefix(15).allSatisfy { !$0 })
    #expect(reports.suffix(5).allSatisfy { $0 })
  }

  @Test func aSteadyConnectionStartsOver() {
    var health = StreamHealth()
    _ = health.fail(at: start)
    health.open(at: start + .seconds(5))
    // It lasted long enough, so this is a new gap and not the old one.
    let afterSteady = health.fail(at: start + .seconds(6))
    #expect(!afterSteady)
    health.recover()
    let afterRecovery = health.fail(at: start + .seconds(30))
    #expect(!afterRecovery)
  }

  @Test func failedReconnectsDoNotExtendTheLastConnection() {
    var health = StreamHealth()
    health.open(at: start)
    let drop = start + .milliseconds(100)
    #expect(health.fail(at: drop) == false)
    #expect(health.fail(at: drop + StreamHealth.patience) == true)
  }
}
