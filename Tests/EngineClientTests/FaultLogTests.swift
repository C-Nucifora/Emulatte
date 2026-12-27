import Synchronization
import Testing

@testable import EngineClient

@Suite("Refusal log")
struct FaultLogTests {
  private struct Line: Equatable {
    let fault: LinkFault
    let leftOut: Int
  }

  /// The clock moves only here.
  @Test func aProcessThatKeepsAskingFillsNoLog() {
    let start = SuspendingClock.now
    let time = Mutex(start)
    let lines = Mutex<[Line]>([])
    let log = FaultLog(
      now: { time.withLock { $0 } },
      write: { fault, leftOut in
        lines.withLock { $0.append(Line(fault: fault, leftOut: leftOut)) }
      })
    for _ in 0..<1000 { log.report(.notOurs) }
    #expect(lines.withLock { $0.count } == FaultLog.limit)
    // Another reason still gets through.
    log.report(.noProgram)
    #expect(lines.withLock { $0.last } == Line(fault: .noProgram, leftOut: 0))

    time.withLock { $0 = start + FaultLog.window }
    for _ in 0..<2 { log.report(.notOurs) }
    #expect(
      lines.withLock { Array($0.suffix(2)) }
        == [
          Line(fault: .notOurs, leftOut: 1000 - FaultLog.limit), Line(fault: .notOurs, leftOut: 0),
        ])
  }
}
