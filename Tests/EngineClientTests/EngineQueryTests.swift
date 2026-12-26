import Foundation
import Synchronization
import Testing

@testable import EngineClient

@Suite("Engine queries")
struct EngineQueryTests {
  @Test func capabilityWords() throws {
    #expect(try EngineQuery.capabilities(" stats  future\tstats ") == ["stats", "future"])
    #expect(try EngineQuery.capabilities("").isEmpty)
  }

  @Test func countRepeatedFeaturesBeforeDeduplication() throws {
    let full = String(repeating: "stats ", count: 256)
    #expect(try EngineQuery.capabilities(full) == ["stats"])
    #expect(throws: EngineError.replyTooLarge) { try EngineQuery.capabilities(full + "stats") }
    let word = String(repeating: "é", count: 128)
    #expect(try EngineQuery.capabilities(word) == [word])
    #expect(throws: EngineError.replyTooLarge) { try EngineQuery.capabilities("stats " + word + "x") }
  }

  @Test func mixedRepliesKeepCommandOrder() throws {
    #expect(EngineQuery.features.rawValue == "features")
    #expect(EngineQuery.stats.rawValue == "stats")
    let queue = ReplyQueue()
    let replies = Mutex<[Result<String, EngineError>]>([])
    for command in ["features", "pause", "stats", "features", "resume"] {
      try queue.expect(command, { result in replies.withLock { $0.append(result) } }) { _ in }
    }
    for line in ["ok stats  future\tstats", "ok", "ok net.udp=1", "error unknown command", "ok"] {
      try queue.receive(line)
    }
    let received = replies.withLock { $0 }
    #expect(received == [
      .success("stats  future\tstats"), .success(""), .success("net.udp=1"),
      .failure(.rejected(command: "features", reason: "unknown command")), .success(""),
    ])
    #expect(throws: EngineError.protocolViolation(line: "ok")) { try queue.receive("ok") }
  }

  @Test func invalidReplyDoesNotConsumeACommand() throws {
    let queue = ReplyQueue()
    try queue.expect("stats", { result in #expect(result == .success("x=1")) }) { _ in }
    #expect(throws: EngineError.protocolViolation(line: "okay")) { try queue.receive("okay") }
    try queue.receive("ok x=1")
  }

  @Test func disconnectFailsPendingCommandsOnceAndRefusesNewOnes() throws {
    let queue = ReplyQueue()
    let replies = Mutex<[Result<String, EngineError>]>([])
    try queue.expect("stats", { result in replies.withLock { $0.append(result) } }) { _ in }
    queue.end(.disconnected)
    queue.end(.disconnected)
    #expect(replies.withLock { $0 } == [.failure(.disconnected)])
    #expect(throws: EngineError.disconnected) {
      try queue.expect("features", { _ in }) { _ in Issue.record("Sent after disconnect") }
    }
  }

  // The engine's stats.rs test after patch 0013.
  private let body = """
    cpu0.mmio=0 cpu0.hvc=0 cpu0.wfi=0 cpu0.vtimer=0 cpu0.sysreg=0 cpu0.canceled=0 cpu0.smc=0 cpu0.skipped=0 \
    cpu1.mmio=0 cpu1.hvc=0 cpu1.wfi=2 cpu1.vtimer=0 cpu1.sysreg=0 cpu1.canceled=0 cpu1.smc=0 cpu1.skipped=0 \
    mmio.gpu0.isr=2 display3.published=0 display3.read=0 display3.skipped=1 display3.unchanged=0 \
    disk.flushes=0 disk.flush_us=250 disk.syncs=0 net.tcp=0 net.udp=1
    """

  @Test func parsesEngineFixture() throws {
    let stats = try EngineStats(body: body)
    #expect(stats.exits.count == 2)
    #expect(stats.exits[0]?.count == 8)
    #expect(stats.exits[1]?["wfi"] == 2)
    #expect(stats.mmio == ["gpu0.isr": 2])
    #expect(stats.displays.count == 1)
    let display = try #require(stats.displays[3])
    #expect(display.published == 0)
    #expect(display.read == 0)
    #expect(display.skipped == 1)
    #expect(display.unchanged == 0)
    #expect(stats.flushes == 0)
    #expect(stats.flushMicroseconds == 250)
    #expect(stats.syncs == 0)
    #expect(stats.tcp == 0)
    #expect(stats.udp == 1)
  }

  @Test func olderEnginesCanReportPunchesWithoutSupportOrTimingKeys() throws {
    let stats = try EngineStats(body: body + """
       disk.discards=2 disk.discard_bytes=8192 disk.discard_rejected=0 disk.discard_errors=0 \
      disk.punched_bytes=8192 disk.punch_errors=0
      """)
    #expect(stats.punchUnsupported == nil)
    let data = try JSONEncoder().encode(stats)
    let saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(saved["disk.punched_bytes"] as? Int == 8192)
    #expect(saved["disk.punch_unsupported"] == nil)
    #expect(saved["disk.punch_us"] == nil)
    #expect(saved["disk.punch_max_us"] == nil)
  }

  @Test func diagnosticsIncludeOnlyReportedPunchCounters() throws {
    func encoded(_ reply: String) throws -> [String: Any] {
      let data = try JSONEncoder().encode(EngineStats(body: reply))
      return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
    let old = try encoded(body)
    #expect(old["disk.punched_bytes"] == nil)
    #expect(old["disk.punch_errors"] == nil)
    #expect(try EngineStats(body: body).punchUnsupported == nil)
    let first = body + """
       disk.discards=3 disk.discard_bytes=8192 disk.discard_rejected=1 disk.discard_errors=0 \
      disk.punched_bytes=4096 disk.punch_errors=0 disk.future=1024
      """
    let original = try encoded(first)
    #expect(Set(original.keys).subtracting(old.keys) == ["disk.punched_bytes", "disk.punch_errors"])
    #expect(original["disk.punched_bytes"] as? Int == 4096)
    #expect(original["disk.punch_errors"] as? Int == 0)
    for value in [0, 1] {
      let reply = first + " disk.punch_unsupported=\(value) disk.punch_us=91 disk.punch_max_us=73"
      let new = try encoded(reply)
      #expect(Set(new.keys).subtracting(original.keys) == [
        "disk.punch_unsupported", "disk.punch_us", "disk.punch_max_us",
      ])
      #expect(try EngineStats(body: reply).punchUnsupported == UInt64(value))
      #expect(new["disk.punch_unsupported"] as? Int == value)
      #expect(new["disk.punch_us"] as? Int == 91)
      #expect(new["disk.punch_max_us"] as? Int == 73)
    }
  }

  @Test func statsCountsAndKeyBytes() throws {
    let required = "disk.flushes=1 disk.flush_us=2 disk.syncs=3 net.tcp=4 net.udp=5"
    let full = required + (0..<(16_384 - 5)).map { " mmio.x\($0)=1" }.joined()
    #expect(try EngineStats(body: full).mmio.count == 16_384 - 5)
    #expect(throws: EngineError.replyTooLarge) { try EngineStats(body: full + " extra=1") }
    let key = String(repeating: "é", count: 128)
    #expect(try EngineStats(body: required + " " + key + "=1").tcp == 4)
    #expect(throws: EngineError.replyTooLarge) { try EngineStats(body: required + " " + key + "x=1") }
  }

  @Test func sparseCountersAndFutureFields() throws {
    let stats = try EngineStats(body: """
      mmio.rtc=1 mmio.console2.notify=17 display15.published=8 display15.read=9 display15.skipped=3 \
      display0.unchanged=1 disk.flushes=4 disk.flush_us=18446744073709551615 disk.syncs=5 net.tcp=6 net.udp=7 future=1
      """)
    #expect(stats.exits.isEmpty)
    #expect(stats.mmio == ["rtc": 1, "console2.notify": 17])
    #expect(stats.displays[15]?.unchanged == 0)
    #expect(stats.displays[15]?.read == 9)
    let sparse = try #require(stats.displays[0])
    #expect(sparse.published == 0)
    #expect(sparse.read == 0)
    #expect(sparse.skipped == 0)
    #expect(stats.flushMicroseconds == .max)
  }

  @Test(arguments: ["no-value", "=1", "net.tcp=2", "x=-1", "x=18446744073709551616", "display16.read=0"])
  func rejectsInvalidCounters(field: String) {
    #expect(throws: EngineError.self) { try EngineStats(body: body + " " + field) }
    #expect(throws: EngineError.self) { try EngineStats(body: "") }
  }
}

@Suite("Engine identity")
struct EngineIdentityTests {
  @Test func versionAndStartupLine() {
    #expect(EngineIdentity(line: "avo-vmm 0.1.0 release\n")?.variant == "release")
    #expect(EngineIdentity(line: "[vmm] avo-vmm 1.2.3-dev developer")?.line == "avo-vmm 1.2.3-dev developer")
    #expect(EngineIdentity(line: "avo-vmm-dev 0.1.0 release") == nil)
    #expect(EngineIdentity(line: "avo-vmm 0.1.0 unknown") == nil)
    #expect(EngineIdentity(line: "avo-vmm 0.1.0 release\nextra") == nil)
  }
}
